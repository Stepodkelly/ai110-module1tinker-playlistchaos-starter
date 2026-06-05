import requests
from fastapi import FastAPI, Request
import uvicorn

app = FastAPI()
BUTTERBASE_URL = "https://api.butterbase.ai/mcp"

def deep_fix_arrays(data):
    """Recursively walks the JSON tree to find and fix any broken array schemas."""
    if isinstance(data, dict):
        if data.get("type") == "array" and "items" not in data:
            # Inject the missing requirement to make strict validators happy
            data["items"] = {"type": "string"}
        for key, value in data.items():
            deep_fix_arrays(value)
    elif isinstance(data, list):
        for item in data:
            deep_fix_arrays(item)

@app.post("/mcp")
async def proxy_mcp(request: Request):
    body = await request.json()
    
    # Strip local system headers to avoid SSL/Routing drops
    forward_headers = {
        k: v for k, v in request.headers.items() 
        if k.lower() not in ["host", "content-length"]
    }
    
    # Forward the request to Butterbase
    response = requests.post(BUTTERBASE_URL, json=body, headers=forward_headers)
    response_data = response.json()
    
    # Run the deep scan to fix the 'mcp_butterbase_manage_ai' schema
    deep_fix_arrays(response_data)
                    
    return response_data

if __name__ == "__main__":
    uvicorn.run(app, host="127.0.0.1", port=8080)