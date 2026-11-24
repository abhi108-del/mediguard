import json
import logging
import sys
import time
import uuid
from datetime import datetime, timezone
from pathlib import Path

from fastapi import FastAPI, Depends, HTTPException, Request
from fastapi.responses import HTMLResponse
from sqlalchemy.orm import Session

from . import db as dbm
from .models import PatientIn, PatientOut, VitalIn, VitalOut, PatientDetail
from .version import BUILD_VERSION

logger = logging.getLogger("mediguard")
logging.basicConfig(stream=sys.stdout, level=logging.INFO, format="%(message)s")

STATIC = Path(__file__).parent / "static"

app = FastAPI(title="MediGuard Patient API", version=BUILD_VERSION)
dbm.init_db()


@app.middleware("http")
async def access_log(request: Request, call_next):
    rid = uuid.uuid4().hex[:4]
    start = time.perf_counter()
    response = await call_next(request)
    latency_ms = round((time.perf_counter() - start) * 1000, 1)
    logger.info(json.dumps({
        "ts": datetime.now(timezone.utc).isoformat(),
        "req": rid,
        "method": request.method,
        "ep": request.url.path,
        "status": response.status_code,
        "latency_ms": latency_ms,
        "version": BUILD_VERSION,
    }))
    return response


@app.get("/health")
def health():
    return {"status": "ok"}


@app.get("/version")
def version():
    return {"version": BUILD_VERSION}


@app.post("/patients", response_model=PatientOut, status_code=201)
def create_patient(payload: PatientIn, db: Session = Depends(dbm.get_db)):
    patient = dbm.Patient(name=payload.name, age=payload.age)
    db.add(patient)
    db.commit()
    db.refresh(patient)
    return patient


@app.get("/patients/{patient_id}", response_model=PatientDetail)
def get_patient(patient_id: int, db: Session = Depends(dbm.get_db)):
    patient = db.get(dbm.Patient, patient_id)
    if patient is None:
        raise HTTPException(status_code=404, detail="patient not found")
    return patient


@app.post("/patients/{patient_id}/vitals", response_model=VitalOut, status_code=201)
def add_vital(patient_id: int, payload: VitalIn, db: Session = Depends(dbm.get_db)):
    patient = db.get(dbm.Patient, patient_id)
    if patient is None:
        raise HTTPException(status_code=404, detail="patient not found")
    vital = dbm.Vital(patient_id=patient_id, **payload.model_dump())
    db.add(vital)
    db.commit()
    db.refresh(vital)
    return vital


@app.get("/", response_class=HTMLResponse)
def index():
    return (STATIC / "index.html").read_text()
