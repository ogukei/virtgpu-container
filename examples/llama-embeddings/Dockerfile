FROM python:3.13-slim
RUN pip install --no-cache-dir openai==3.51.0
COPY search.py /search.py
ENTRYPOINT ["python", "/search.py"]
