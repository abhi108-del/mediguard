import os
import pathlib

os.environ["DATABASE_URL"] = "sqlite:///./test_mediguard.db"
os.environ["BUILD_VERSION"] = "test"

_dbfile = pathlib.Path("test_mediguard.db")
if _dbfile.exists():
    _dbfile.unlink()
