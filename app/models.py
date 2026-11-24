from datetime import datetime

from pydantic import BaseModel, Field


class PatientIn(BaseModel):
    name: str = Field(min_length=1, max_length=120)
    age: int = Field(ge=0, le=130)


class PatientOut(BaseModel):
    id: int
    name: str
    age: int

    model_config = {"from_attributes": True}


class VitalIn(BaseModel):
    heart_rate: int = Field(ge=0, le=300)
    systolic: int = Field(ge=0, le=300)
    diastolic: int = Field(ge=0, le=200)
    spo2: int = Field(ge=0, le=100)


class VitalOut(VitalIn):
    id: int
    recorded_at: datetime

    model_config = {"from_attributes": True}


class PatientDetail(PatientOut):
    vitals: list[VitalOut] = []
