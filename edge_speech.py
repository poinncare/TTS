import asyncio
import sys

import edge_tts


async def synthesize(text):
    if not text.strip():
        return False

    speech = edge_tts.Communicate(
        text,
        "en-US-AvaMultilingualNeural",
        connect_timeout=10,
        receive_timeout=25,
    )
    wrote_audio = False
    async for part in speech.stream():
        if part["type"] == "audio":
            sys.stdout.buffer.write(part["data"])
            sys.stdout.buffer.flush()
            wrote_audio = True
    return wrote_audio


if __name__ == "__main__":
    try:
        text = sys.stdin.buffer.read().decode("utf-8")
        success = asyncio.run(synthesize(text))
    except Exception:
        # Report failure without logging the selected text or a request URL.
        success = False
    sys.exit(0 if success else 1)
