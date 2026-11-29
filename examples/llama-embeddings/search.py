"""Find the passages of a text that answer a question, by meaning and not by words.

    cat notes.md | docker compose run --rm -T search "what did we decide about the cache?"

llama-server turns the question and every passage into an embedding, a list of numbers that
lies close to those of texts that mean something similar. The passages closest to the question
are the answer.
"""

import re
import sys
import time

from openai import OpenAI

# EmbeddingGemma is told which side of a search a text is on
QUESTION = "task: search result | query: {text}"
PASSAGE = "title: {title} | text: {text}"
SHOWN = 3
PASSAGE_SIZE = 1200  # characters, well under the 2048 tokens the model reads at once
HEADING = re.compile(r"#{1,6}(?:\s+(.*))?$")


def paragraphs(text):
    """The paragraphs of a text, each with the Markdown heading it stands under."""
    title, lines, fence = "none", [], None
    for line in text.splitlines():
        mark = line.strip()[:3]
        if mark in ("```", "~~~") and mark not in line.strip()[3:]:
            # a code block runs to the next line with the same mark, blank lines and # included
            fence = None if fence == mark else fence or mark
        heading = None if fence else HEADING.match(line)
        if lines and (heading or not (fence or line.strip())):
            yield title, "\n".join(lines)
            lines = []
        if heading:
            title = (heading[1] or "").strip(" #")[:80] or "none"
        elif fence or line.strip():
            lines.append(line)
    if lines:
        yield title, "\n".join(lines)


def pieces(paragraph):
    """A paragraph, cut at line ends when it is longer than a passage may be."""
    while len(paragraph) > PASSAGE_SIZE:
        end = paragraph.rfind("\n", 0, PASSAGE_SIZE) + 1 or PASSAGE_SIZE
        yield paragraph[:end].rstrip("\n")
        paragraph = paragraph[end:]
    yield paragraph


def passages(text):
    """Paragraphs under one heading, joined up to a size that answers a question."""
    title, passage = None, ""
    for heading, paragraph in paragraphs(text):
        for piece in filter(str.strip, pieces(paragraph)):
            if passage and (heading != title or len(passage) + len(piece) + 2 > PASSAGE_SIZE):
                yield title, passage
                passage = ""
            title, passage = heading, f"{passage}\n\n{piece}" if passage else piece
    if passage:
        yield title, passage


def embed(client, texts):
    """One embedding for each text. The server returns them at length 1."""
    vectors = []
    for i in range(0, len(texts), 32):
        reply = client.embeddings.create(model="local", input=texts[i : i + 32])
        vectors += [item.embedding for item in reply.data]
    return vectors


def main():
    if len(sys.argv) != 2 or sys.stdin.isatty():
        sys.exit('usage: cat TEXT... | docker compose run --rm -T search "QUESTION"')
    found = list(passages(sys.stdin.read()))
    if not found:
        sys.exit("no text on standard input")

    client = OpenAI()
    # llama-server takes no requests until it has loaded the model, and its first start
    # downloads it: keep trying instead of failing. For this request only: a text that the
    # server refuses is to fail, not to be sent a hundred times.
    client.with_options(max_retries=100).models.list()

    start = time.monotonic()
    vectors = embed(client, [PASSAGE.format(title=t, text=p) for t, p in found])
    print(f"{len(found)} passages embedded in {time.monotonic() - start:.2f} s\n")

    (question,) = embed(client, [QUESTION.format(text=sys.argv[1][:PASSAGE_SIZE])])
    # at length 1, the sum of the products is the cosine of the angle between two embeddings
    scores = [sum(a * b for a, b in zip(question, vector)) for vector in vectors]
    for score, (title, passage) in sorted(zip(scores, found), reverse=True)[:SHOWN]:
        print(f"{score:.2f}  {title}")
        print("".join(f"      {line}\n" for line in passage.splitlines()))


main()
