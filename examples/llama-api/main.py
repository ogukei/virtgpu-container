"""Ask llama-server one question through its OpenAI-compatible API."""

from openai import OpenAI

# llama-server takes no requests until it has loaded the model, and its first start downloads
# it: keep trying instead of failing, and wait for it here, before the question is shown
client = OpenAI(max_retries=100)
client.models.list()

question = "Why is the sky blue? Answer in two sentences."
print(f"> {question}")
reply = client.chat.completions.create(
    model="local",  # llama-server serves the one model it loaded, whatever the name
    messages=[{"role": "user", "content": question}],
)
print(reply.choices[0].message.content)
