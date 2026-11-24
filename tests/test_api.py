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
