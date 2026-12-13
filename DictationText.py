"""English dictation conventions. Operates only on the current utterance."""
import re

_COMMAND = re.compile(
    r"\b(?P<literal>literal\s+)?(?P<command>what\s+i\s+really\s+mean\s+is"
    r"|delete\s+(?:the\s+)?last\s+sentence"
    r"(?:[.,:;!?\s-]+here(?:['’]s| is) what i really meant)?)\b", re.I)
_SENTENCE = re.compile(r'(?<=[.!?])["”’)]*\s+|\n+')
_LIST = re.compile(r"\b(?:start (?:a )?)?(numbered list|bullet(?:ed)? list|bullet points)\b", re.I)
_NUMBERS = "one two three four five six seven eight nine ten eleven twelve thirteen fourteen fifteen sixteen seventeen eighteen nineteen twenty".split()
_MARKER = re.compile(r"\b(?:(?:number|item)\s+)?(" + "|".join(_NUMBERS) + r"|[1-9]\d?)\b(?![.:]\d)", re.I)
_BULLET = re.compile(r"\b(?:next (?:bullet(?: point)?|item)|bullet(?: point)?|new bullet)\b", re.I)
_EDGE = " \t\n,;:–—-"
_START = _EDGE + ".!?"

def restore_pauses(text, words):
    """Before a correction, recover sentence breaks that ASR rendered as commas."""
    cmd = _COMMAND.search(text)
    if not cmd:
        return text
    offset = 0
    for i, word in enumerate(words[:-1]):
        token = word["word"]
        at = text.find(token, offset)
        if at < 0 or at >= cmd.start():
            break
        offset = at + len(token)
        if token.endswith(",") and words[i+1]["start"] - word["end"] >= 0.20:
            text = text[:offset-1] + "." + text[offset:]
    return text

def _capital(text):
    return text[:1].upper() + text[1:] if text[:1].islower() and not text[1:2].isupper() else text

def _drop_sentence(text):
    text = text.rstrip(_EDGE)
    for match in reversed(list(_SENTENCE.finditer(text))):
        before = text[:match.start()]
        if not re.search(r"\b(?:dr|mr|mrs|ms|prof|e\.g|i\.e|[a-z])\.$", before, re.I):
            return text[:match.end()].rstrip()
    return ""

def corrections(text):
    output, offset = "", 0
    for m in _COMMAND.finditer(text):
        output += text[offset:m.start()]
        offset = m.end()
        if m['literal'] or not output.strip(_START) or output.rstrip().endswith(('"', '“')):
            output += m['command']
            continue
        output = _drop_sentence(output)
        output = output + " " if output else ""
        offset += len(text[offset:]) - len(text[offset:].lstrip(_START))
    return (output + text[offset:]).strip()

def _list_parts(body, numbered):
    if not numbered:
        parts = _BULLET.split(body)
        if len(parts) == 1:
            parts = re.split(r"(?<=[.!?])\s+|;\s+|,\s+(?:and\s+)?", body)
        return parts
    starts = []
    # With no punctuation, require at least three consecutive spoken markers.
    sequence = [m[1].lower() for m in _MARKER.finditer(body)]
    plain = sequence[:3] in (["1", "2", "3"], ["one", "two", "three"])
    for marker in _MARKER.finditer(body):
        word = marker[1].lower()
        n = int(word) if word.isdigit() else _NUMBERS.index(word) + 1
        if n != len(starts) + 1:
            continue
        before = body[:marker.start()]
        if not starts and before.strip(_START):
            continue
        # Keep dates, amounts and quantities inside an item.
        explicit = marker[0].lower().startswith(("number ", "item "))
        if starts and not plain and not explicit and not before.rstrip().endswith((".", ",", ";", ":", "!", "?", "–", "—")) and not body[marker.end():].startswith((".", ")", ",", ":")):
            continue
        starts.append(marker.span())
    if not starts:
        return _BULLET.split(body)
    return [body[end:starts[i+1][0] if i+1 < len(starts) else None] for i, (_, end) in enumerate(starts)]

def grammar(text):
    text = re.sub(r"\b(?:uh+|um+|erm+)\b(?:[,.]\s*|\s+)?", "", text, flags=re.I)
    text = re.sub(r"\s+([,.!?])", r"\1", text)
    text = re.sub(r" +", " ", text).strip()
    for pattern, replacement in (
        (r"\bi\b", "I"), (r"\b(?:gonna)\b", "going to"), (r"\bwanna\b", "want to"),
        (r"\b(could|should|would) of\b", r"\1 have"),
        (r"\b(we|they|you) was\b", r"\1 were"),
        (r"\b(we|they|you) (?:is|am)\b", r"\1 are"),
        (r"\b(we|they|you) has\b", r"\1 have"),
        (r"\b(he|she|it) don['’]t\b", r"\1 doesn’t"),
        (r"\bI is\b", "I am"),
        (r"(^|[.!?]\s+)(please|we|i|the|can you)[, ]+\2\b", r"\1\2"),
    ):
        text = re.sub(pattern, replacement, text, flags=re.I)
    text = re.sub(r"\b(at|until|by|from) (1[0-2]|[1-9])\.([0-5]\d)\b", r"\1 \2:\3", text, flags=re.I)
    return re.sub(r"(^|[.!?]\s+)([a-z])", lambda m: m[1]+m[2].upper(), text)

def format_text(raw, vocabulary=None, final=True):
    text = corrections(raw.strip())
    match = _LIST.search(text)
    if match and (not text[:match.start()].strip() or text[:match.start()].rstrip().endswith((".",":","!","?"))):
        numbered = match[1].lower() == "numbered list"
        body = text[match.end():].lstrip(_START)
        items = [item.strip().lstrip(_START + ")").rstrip(_EDGE) for item in _list_parts(body, numbered)]
        items = [item for item in items if item]
        if items:
            lines = [grammar(text[:match.start()])] if match.start() else []
            for i,item in enumerate(items, 1):
                lines.append((f"{i}. " if numbered else "• ") + _capital(grammar(item)))
            text = "\n".join(lines)
    else:
        text = grammar(text)
        if final and text and text[-1].isalnum():
            text += "?" if re.match(r"^(?:can|could|will|would|did|do|are|is|what|when|how|where|why|who)\b",text,re.I) else "."
    # One literal substitution pass. Never interpret vocabulary as commands or regex.
    if vocabulary:
        terms = {k.lower():v for k,v in vocabulary.items() if k and v}
        if terms:
            pattern = r"(?<!\w)(?:" + "|".join(re.escape(k) for k in sorted(terms,key=len,reverse=True)) + r")(?!\w)"
            text = re.sub(pattern, lambda m: terms.get(m[0].lower(),m[0]), text, flags=re.I)
    return text.strip()
