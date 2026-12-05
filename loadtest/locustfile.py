"""Load test for MediGuard: simulated clinicians on a ward round.

Each simulated clinician registers patients, records vital signs and reviews
patient charts, with a short pause between actions. Run it through the front
door (http://mediguard.local) so the traffic takes the same path as a real
user: edge proxy -> Envoy Gateway -> API pods. See loadtest/run-loadtest.sh.
"""
import random

from locust import HttpUser, between, task

FIRST_NAMES = ["Asha", "Ravi", "Meera", "Arjun", "Divya", "Kiran", "Neha", "Vikram"]
LAST_NAMES = ["Rao", "Sharma", "Iyer", "Reddy", "Nair", "Gupta", "Menon", "Das"]


class Clinician(HttpUser):
    wait_time = between(0.5, 2)

    def on_start(self):
        # Every clinician starts their round by admitting one patient.
        self.patient_ids = []
        self.admit_patient()

    @task(2)
    def admit_patient(self):
        payload = {
            "name": f"{random.choice(FIRST_NAMES)} {random.choice(LAST_NAMES)}",
            "age": random.randint(1, 95),
        }
        with self.client.post("/patients", json=payload, name="POST /patients",
                              catch_response=True) as resp:
            if resp.status_code == 201:
                self.patient_ids.append(resp.json()["id"])
                resp.success()
            else:
                resp.failure(f"admit failed: HTTP {resp.status_code}")

    @task(5)
    def record_vitals(self):
        if not self.patient_ids:
            return
        payload = {
            "heart_rate": random.randint(55, 120),
            "systolic": random.randint(95, 165),
            "diastolic": random.randint(60, 100),
            "spo2": random.randint(88, 100),
        }
        self.client.post(f"/patients/{random.choice(self.patient_ids)}/vitals",
                         json=payload, name="POST /patients/{id}/vitals")

    @task(6)
    def review_chart(self):
        if not self.patient_ids:
            return
        self.client.get(f"/patients/{random.choice(self.patient_ids)}",
                        name="GET /patients/{id}")

    @task(1)
    def open_dashboard(self):
        self.client.get("/", name="GET /")
