from fastapi.testclient import TestClient

from app.main import app

client = TestClient(app)


def test_health():
    r = client.get("/health")
    assert r.status_code == 200
    assert r.json() == {"status": "ok"}


def test_version():
    r = client.get("/version")
    assert r.status_code == 200
    assert r.json()["version"] == "test"


def test_create_and_get_patient():
    r = client.post("/patients", json={"name": "Asha", "age": 34})
    assert r.status_code == 201
    pid = r.json()["id"]

    r = client.get(f"/patients/{pid}")
    assert r.status_code == 200
    body = r.json()
    assert body["name"] == "Asha"
    assert body["vitals"] == []


def test_add_vitals_and_history():
    pid = client.post("/patients", json={"name": "Ravi", "age": 51}).json()["id"]

    r = client.post(
        f"/patients/{pid}/vitals",
        json={"heart_rate": 78, "systolic": 120, "diastolic": 80, "spo2": 98},
    )
    assert r.status_code == 201

    r = client.get(f"/patients/{pid}")
    assert len(r.json()["vitals"]) == 1
    assert r.json()["vitals"][0]["heart_rate"] == 78


def test_patient_not_found():
    assert client.get("/patients/999999").status_code == 404


def test_vitals_validation_rejects_bad_spo2():
    pid = client.post("/patients", json={"name": "Meera", "age": 29}).json()["id"]
    r = client.post(
        f"/patients/{pid}/vitals",
        json={"heart_rate": 70, "systolic": 110, "diastolic": 70, "spo2": 150},
    )
    assert r.status_code == 422


def test_vitals_for_unknown_patient_404():
    r = client.post(
        "/patients/999999/vitals",
        json={"heart_rate": 70, "systolic": 110, "diastolic": 70, "spo2": 97},
    )
    assert r.status_code == 404


def test_patient_validation_rejects_bad_input():
    assert client.post("/patients", json={"name": "Old", "age": 200}).status_code == 422
    assert client.post("/patients", json={"name": "", "age": 30}).status_code == 422


def test_dashboard_page_is_served():
    r = client.get("/")
    assert r.status_code == 200
    assert r.headers["content-type"].startswith("text/html")
    assert "MediGuard" in r.text


def test_access_log_is_structured_json(caplog):
    # The ELK pipeline depends on this exact format: one JSON object per request.
    import json

    with caplog.at_level("INFO", logger="mediguard"):
        client.get("/version")
    ours = [r for r in caplog.records if r.name == "mediguard"]
    entry = json.loads(ours[-1].getMessage())
    assert entry["ep"] == "/version"
    assert entry["status"] == 200
    assert entry["version"] == "test"
    assert {"ts", "req", "method", "latency_ms"} <= entry.keys()
