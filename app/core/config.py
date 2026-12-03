"""Central environment configuration, loaded when the application starts."""

from pathlib import Path
from typing import Literal

from pydantic import Field, SecretStr, field_validator
from pydantic_settings import BaseSettings, SettingsConfigDict


class Settings(BaseSettings):
    model_config = SettingsConfigDict(
        env_file=".env",
        env_file_encoding="utf-8",
        extra="ignore",
        hide_input_in_errors=True,
    )

    admin_token: SecretStr | None = None
    admin_planar_photo_target: int = Field(default=3, ge=1, le=4)
    admin_multiview_photo_target: int = Field(default=4, ge=2, le=4)
    admin_capture_server_enabled: bool = False
    admin_capture_model_directory: Path = Path(".local/server-capture")

    app_env: str = Field(default="development", min_length=1)
    app_host: str = Field(default="0.0.0.0", min_length=1)
    app_port: int = Field(default=8001, ge=1, le=65535)
    openai_api_key: SecretStr | None = None
    llm_model: str = Field(default="gpt-4.1-mini-2025-04-14", min_length=1)
    # Content AI for the admin "Write with AI" button: "auto" uses Gemini when
    # GEMINI_API_KEY is set (free tier), else OpenAI.
    content_ai: Literal["auto", "openai", "gemini"] = "auto"
    gemini_api_key: SecretStr | None = None
    # gemini-2.5-flash is closed to new API keys (Dec 2026); Google's suggested
    # replacement. Any Gemini model can be set with GEMINI_MODEL.
    gemini_model: str = Field(default="gemini-3.5-flash-lite", min_length=1)
    # Private bucket for training footage from the VA Capture app.
    dataset_bucket: str | None = None
    embedding_model: str = Field(default="text-embedding-3-small", min_length=1)
    embedding_dimensions: int = Field(default=1536, ge=1, le=3072)
    vector_index_name: str = Field(default="visitadvisor_identity_v1", min_length=1)

    ocr_model: str = Field(default="gpt-4.1-mini-2025-04-14", min_length=1)
    ocr_timeout_seconds: float = Field(default=30, ge=1, le=60)
    visual_enabled: bool = False
    visual_geometry_object_ids: list[str] = Field(default_factory=list, max_length=12)
    visual_evaluation_enabled: bool = False
    visual_evaluation_root: Path = Path("tests/data")
    live_camera_location_id: str | None = None
    live_camera_object_ids: list[str] = Field(default_factory=list, max_length=12)
    live_camera_geometry_rerank: bool = False
    live_camera_adaptive: bool = False
    live_camera_object_regions: bool = False
    live_camera_preload: bool = True
    live_camera_inference_budget_ms: int = Field(default=1500, ge=250, le=2000)
    live_camera_calibration: Path | None = None
    live_camera_refresh_seconds: int = Field(default=30, ge=5, le=120)
    live_camera_bundle: Path = Path(".local/live-camera")
    live_camera_package_cache: Path = Path(".local/venue-packages")
    # Off until the owner approves publishing derived reference descriptors.
    live_camera_offline_packages: bool = False

    mongodb_uri: SecretStr
    mongodb_database: str = Field(default="visitadvisor", min_length=1)

    @field_validator("mongodb_uri")
    @classmethod
    def validate_uri(cls, value: SecretStr) -> SecretStr:
        uri = value.get_secret_value()
        if not uri.startswith(("mongodb://", "mongodb+srv://")):
            raise ValueError("MONGODB_URI must be a non-empty MongoDB connection URI")
        return value

    @field_validator("mongodb_database")
    @classmethod
    def validate_database(cls, value: str) -> str:
        if not value.strip() or any(char in value for char in '/\\. "$*<>:|?\x00'):
            raise ValueError("MONGODB_DATABASE must be a valid database name")
        return value
