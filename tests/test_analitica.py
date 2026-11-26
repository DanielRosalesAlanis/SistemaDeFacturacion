"""Pruebas de la base analítica (RDS 2) y su interconexión con RDS 1.
Corren dentro de una transacción en RDS 2 que se revierte al final."""
from datetime import date, timedelta

import pytest

pytestmark = pytest.mark.usefixtures("con_analitica")


def test_salud_reporta_ambas_bases(cliente):
    r = cliente.get("/api/salud")
    assert r.status_code == 200
    assert r.json["base_de_datos"] == "conectada" and r.json["base_analitica"] == "conectada"


def test_analitica_exige_token(cliente):
    assert cliente.get("/api/analitica/resumen").status_code == 401
    assert cliente.post("/api/analitica/sincronizar").status_code == 401


def test_sincronizar_solo_gerente(cliente, token):
    for usuario in ("ana.torres", "carlos.ruiz", "diego.salas"):
        assert cliente.post("/api/analitica/sincronizar", headers=token(usuario)).status_code == 403


def test_sincronizacion_y_conciliacion(cliente, token):
    gerente = token("laura.mendez")
    r = cliente.post("/api/analitica/sincronizar", headers=gerente)
    assert r.status_code == 200, r.json
    assert r.json["id_sincronizacion"] > 0 and "facturas" in r.json
    c = cliente.get("/api/analitica/conciliacion", headers=gerente)
    assert c.status_code == 200 and c.json["cuadra"] is True
    assert c.json["transaccional"]["facturas"] == c.json["analitica"]["facturas"]

    resumen = cliente.get("/api/analitica/resumen", headers=token("diego.salas"))
    assert resumen.status_code == 200 and resumen.json["estado_ultima"] == "OK"
    kpi = cliente.get("/api/analitica/reportes/kpi-clientes", headers=token("diego.salas"))
    assert kpi.status_code == 200 and all(k["segmento"] in "ABC" for k in kpi.json)


def test_snapshot_de_antiguedad(cliente, token):
    gerente = token("laura.mendez")
    cliente.post("/api/analitica/sincronizar", headers=gerente)
    r = cliente.post("/api/analitica/snapshots", headers=gerente, json={"fecha_corte": date.today().isoformat()})
    assert r.status_code == 201
    detalle = cliente.get(f"/api/analitica/snapshots/{r.json['id_snapshot']}", headers=token("ana.torres"))
    assert detalle.status_code == 200
    assert sum(float(d["saldo_total"]) for d in detalle.json["detalle"]) == \
        pytest.approx(float(detalle.json["snapshot"]["saldo_total"]))


def test_reglas_de_la_base_analitica(cliente, token):
    gerente = token("laura.mendez")
    futura = (date.today() + timedelta(days=30)).isoformat()
    r = cliente.post("/api/analitica/snapshots", headers=gerente, json={"fecha_corte": futura})
    assert r.status_code == 422 and "RN-34" in r.json["error"]
    r = cliente.post("/api/analitica/snapshots/depurar", headers=gerente, json={"conservar_dias": 5})
    assert r.status_code == 400                                          # pydantic: mínimo 30
    r = cliente.post("/api/analitica/snapshots/depurar", headers=gerente, json={"conservar_dias": 365})
    assert r.status_code == 200 and r.json["borrados"] >= 0


def test_reporte_desconocido_y_entrada_maliciosa(cliente, token):
    h = token("ana.torres")
    assert cliente.get("/api/analitica/reportes/pg_user", headers=h).status_code == 404
    r = cliente.get("/api/analitica/reportes/kpi-clientes;DROP TABLE x", headers=h)
    assert r.status_code == 404
    r = cliente.post("/api/analitica/snapshots", headers=token("laura.mendez"),
                     json={"fecha_corte": "2026-01-01'; DROP SCHEMA analitica;--"})
    assert r.status_code == 400


def test_pagina_analitica(sesion_web):
    web = sesion_web("diego.salas")
    r = web.get("/analitica")
    assert r.status_code == 200 and "Analítica fiscal".encode() in r.data
    assert b"Sincronizar RDS 1" not in r.data                          # botón sólo para el Gerente
    assert web.post("/analitica/sincronizar", data={"csrf": "x"}).status_code in (302, 403)


def test_bitacora_muestra_nombre_y_conciliacion_explica_totales(sesion_web):
    web = sesion_web("laura.mendez")
    r = web.post("/analitica/sincronizar", data={"csrf": _csrf(web)}, follow_redirects=True)
    assert r.status_code == 200
    html = r.data.decode()
    assert "<td>Laura Méndez Ríos</td>" in html             # id_usuario de RDS 2 cruzado con RDS 1 (celda de la bitácora)
    r = web.post("/analitica/conciliar", data={"csrf": _csrf(web)}, follow_redirects=True)
    assert "RDS 1 y RDS 2 cuadran" in r.data.decode() and "incluye borradores y canceladas" in r.data.decode()


def _csrf(web) -> str:
    import re
    return re.search(r'name="csrf" value="([0-9a-f]+)"', web.get("/analitica").data.decode()).group(1)
