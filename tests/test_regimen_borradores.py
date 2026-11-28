"""Revisión 2 (puntos de la primera revisión con el profesor):
RN-38 IVA e ISR según el régimen fiscal del cliente · RN-39 borradores de un día."""
from decimal import Decimal


def _impuestos(cliente, h, idf) -> dict:
    """{('ISR','RETENCION'): (tasa, importe), ...} de una factura."""
    f = cliente.get(f"/api/facturas/{idf}", headers=h).json
    return {(i["clave"], i["tipo"]): (Decimal(i["tasa"]), Decimal(i["importe"])) for i in f["impuestos"]}


# --- RN-38 · Régimen fiscal ----------------------------------------------------------------
def test_catalogo_de_regimenes(cliente, token):
    r = cliente.get("/api/regimenes", headers=token("diego.salas"))
    assert r.status_code == 200
    resico = next(x for x in r.json if x["clave_regimen"] == "626")
    assert resico["retiene_isr"] and resico["retiene_iva"]
    assert {"601", "612", "603"} <= {x["clave_regimen"] for x in r.json}


def test_cliente_resico_retiene_isr_1_25(cliente, token):
    fac = token("ana.torres")
    r = cliente.post("/api/clientes", json={"nombre": "Taller Resico SA de CV", "rfc": "TRE200101AB1",
                                            "correo": "pagos@tre.mx", "clave_regimen": "626"}, headers=fac)
    assert r.status_code == 201, r.json
    idf = cliente.post("/api/facturas", json={"id_cliente": r.json["id_cliente"]}, headers=fac).json["id_factura"]
    cliente.post(f"/api/facturas/{idf}/detalle", json={"id_servicio": 1, "cantidad": 1}, headers=fac)
    imp = _impuestos(cliente, fac, idf)
    assert imp[("ISR", "RETENCION")][0] == Decimal("0.0125")          # RESICO: 1.25 %, no 10 %
    assert imp[("IVA", "RETENCION")][0] == Decimal("0.106667")        # IVA 2/3
    assert imp[("IVA", "TRASLADO")][0] == Decimal("0.16")


def test_mismo_servicio_distinto_regimen_distinto_isr(cliente, token):
    """601 sin retención, 626 con 1.25 % y un cliente con excepción pactada (10 %)."""
    fac = token("ana.torres")
    totales = {}
    for id_cliente in (1, 20, 7):          # 601 · RESICO (626) · 601 con retención pactada
        idf = cliente.post("/api/facturas", json={"id_cliente": id_cliente}, headers=fac).json["id_factura"]
        cliente.post(f"/api/facturas/{idf}/detalle", json={"id_servicio": 1, "cantidad": 1}, headers=fac)
        totales[id_cliente] = _impuestos(cliente, fac, idf).get(("ISR", "RETENCION"), (Decimal(0), Decimal(0)))[0]
    assert totales == {1: Decimal(0), 20: Decimal("0.0125"), 7: Decimal("0.1")}


def test_regimen_que_no_corresponde_al_rfc(cliente, token):
    fac = token("ana.torres")
    r = cliente.post("/api/clientes", json={"nombre": "Ana", "apellido": "Ruiz", "rfc": "RUAA900101AB1",
                                            "correo": "ana@x.mx", "clave_regimen": "601"}, headers=fac)
    assert r.status_code == 422 and r.json["error"].startswith("RN-38")
    r = cliente.post("/api/clientes", json={"nombre": "X SA", "rfc": "XAA010101AB1", "correo": "x@x.mx",
                                            "clave_regimen": "6O1"}, headers=fac)
    assert r.status_code == 400                                       # formato: sólo 3 dígitos


def test_pagina_clientes_muestra_regimen(sesion_web):
    pagina = sesion_web("ana.torres").get("/clientes").data.decode()
    assert "Régimen fiscal" in pagina and "626 · Régimen Simplificado" in pagina


# --- RN-39 · Borradores de un día ----------------------------------------------------------
def _borrador_viejo(cliente, h, conexion) -> int:
    idf = cliente.post("/api/facturas", json={"id_cliente": 1}, headers=h).json["id_factura"]
    conexion.execute("UPDATE facturacion.facturas SET fecha_creacion = now() - interval '25 hours' "
                     "WHERE id_factura = %s", [idf])
    return idf


def test_depurar_borradores_solo_gerente(cliente, token, conexion):
    viejo = _borrador_viejo(cliente, token("ana.torres"), conexion)
    assert cliente.post("/api/facturas/borradores/depurar", headers=token("ana.torres")).status_code == 403
    r = cliente.post("/api/facturas/borradores/depurar", json={"horas": 24}, headers=token("laura.mendez"))
    assert r.status_code == 200 and r.json["borrados"] >= 1
    assert cliente.get(f"/api/facturas/{viejo}", headers=token("laura.mendez")).status_code == 404
    assert cliente.get("/api/facturas/2", headers=token("laura.mendez")).status_code == 200   # emitida intacta


def test_horas_fuera_de_rango(cliente, token):
    r = cliente.post("/api/facturas/borradores/depurar", json={"horas": 0}, headers=token("laura.mendez"))
    assert r.status_code == 400


def test_crear_borrador_depura_los_vencidos(cliente, token, conexion):
    fac = token("ana.torres")
    viejo = _borrador_viejo(cliente, fac, conexion)
    nuevo = cliente.post("/api/facturas", json={"id_cliente": 1}, headers=fac).json["id_factura"]
    assert cliente.get(f"/api/facturas/{viejo}", headers=fac).status_code == 404
    f = cliente.get(f"/api/facturas/{nuevo}", headers=fac).json["factura"]
    assert f["estado"] == "BORRADOR" and f["expira_en"] is not None
