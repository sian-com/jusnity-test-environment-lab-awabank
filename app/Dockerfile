FROM python:3.12-slim

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1

WORKDIR /app
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt

RUN useradd --system --uid 10001 --no-create-home lab_app_user
COPY *.py ./
USER lab_app_user

EXPOSE 8000
CMD ["uvicorn", "portal_app:app", "--host", "0.0.0.0", "--port", "8000"]
