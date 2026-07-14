# hello.py -- a trivial node script an Elyra generic node runs.
import os

greeting = os.environ.get("GREETING", "hello")
value = 7 + 5
print(f"{greeting}: 7 + 5 = {value}")

# Elyra uploads declared 'outputs' back to object storage after the node runs.
with open("result.txt", "w") as f:
    f.write(f"{value}\n")
