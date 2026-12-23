"""Builds the String Catalogs from ru.json and fails if a text in the code has no translation (or the other way round).
Run: python app/tools/strings.py"""
import json, pathlib, re, sys

app = pathlib.Path(__file__).parent.parent
ru = json.loads((app / "tools/ru.json").read_text("utf-8"))
used = set()
for f in (app / "Ryadom").glob("*.swift"):
    text = f.read_text("utf-8")
    for key in re.findall(r'\bL\("((?:[^"\\]|\\.)*?)"\)', text):
        used.add(re.sub(r"\\\((?:[^()]|\([^()]*\))*\)", "%@", key))
    for bare in re.findall(r'(?:Text|Button|Label|Toggle|TextField)\("([^"]*[A-Za-z]{2}[^"]*)"', text):
        if bare not in ("7K2M-9QXD", "name@example.com"):
            sys.exit(f"{f.name}: text outside L(): {bare}")
missing, extra = used - ru["app"].keys(), ru["app"].keys() - used
if missing or extra:
    sys.exit(f"no translation: {sorted(missing)}\nnot used: {sorted(extra)}")

def unit(v): return {"stringUnit": {"state": "translated", "value": v}}
def write(name, strings):
    out = json.dumps({"sourceLanguage": "en", "strings": strings, "version": "1.0"}, ensure_ascii=False, indent=2, sort_keys=True)
    (app / "Ryadom" / name).write_text(out + "\n", "utf-8", newline="\n")

write("Localizable.xcstrings", {k: {"localizations": {"en": unit(k), "ru": unit(v)}} for k, v in ru["app"].items()})
write("InfoPlist.xcstrings", {k: {"localizations": {"en": unit(v[0]), "ru": unit(v[1])}} for k, v in ru["system"].items()})
print(len(used), "texts are translated")
