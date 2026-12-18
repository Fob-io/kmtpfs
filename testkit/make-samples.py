# Writes small made-up test books into samples/: an EPUB and a PDF. Run: python3 -I make-samples.py
import os, zipfile, datetime
here = os.path.dirname(os.path.abspath(__file__))
out = os.path.join(here, "samples")
os.makedirs(out, exist_ok=True)
stamp = datetime.date.today().isoformat()

def epub(path, title, chapters):
    with zipfile.ZipFile(path, "w") as z:
        z.writestr(zipfile.ZipInfo("mimetype"), "application/epub+zip")   # first and stored, as EPUB requires
        z.writestr("META-INF/container.xml", '<?xml version="1.0"?><container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container"><rootfiles><rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/></rootfiles></container>', zipfile.ZIP_DEFLATED)
        items = "".join(f'<item id="c{i}" href="c{i}.xhtml" media-type="application/xhtml+xml"/>' for i in range(len(chapters)))
        spine = "".join(f'<itemref idref="c{i}"/>' for i in range(len(chapters)))
        z.writestr("OEBPS/content.opf", f'<?xml version="1.0" encoding="UTF-8"?><package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="id"><metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:identifier id="id">kmtpfs-test-{title}</dc:identifier><dc:title>{title}</dc:title><dc:creator>kmtpfs test kit</dc:creator><dc:language>it</dc:language><meta property="dcterms:modified">{stamp}T00:00:00Z</meta></metadata><manifest><item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>{items}</manifest><spine>{spine}</spine></package>', zipfile.ZIP_DEFLATED)
        nav = "".join(f'<li><a href="c{i}.xhtml">{h}</a></li>' for i, (h, _) in enumerate(chapters))
        z.writestr("OEBPS/nav.xhtml", f'<?xml version="1.0" encoding="UTF-8"?><html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops"><head><title>{title}</title></head><body><nav epub:type="toc"><ol>{nav}</ol></nav></body></html>', zipfile.ZIP_DEFLATED)
        for i, (h, body) in enumerate(chapters):
            z.writestr(f"OEBPS/c{i}.xhtml", f'<?xml version="1.0" encoding="UTF-8"?><html xmlns="http://www.w3.org/1999/xhtml"><head><title>{h}</title></head><body><h1>{h}</h1>{"".join(f"<p>{p}</p>" for p in body)}</body></html>', zipfile.ZIP_DEFLATED)

def pdf(path, lines):
    text = "BT /F1 14 Tf 72 760 Td 18 TL " + " ".join(f"({l}) '" for l in lines) + " ET"
    objs = ["<< /Type /Catalog /Pages 2 0 R >>", "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
            "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Contents 4 0 R /Resources << /Font << /F1 5 0 R >> >> >>",
            f"<< /Length {len(text)} >>\nstream\n{text}\nendstream", "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>"]
    data = b"%PDF-1.4\n"; offs = []
    for i, o in enumerate(objs, 1):
        offs.append(len(data)); data += f"{i} 0 obj\n{o}\nendobj\n".encode()
    x = len(data)
    data += f"xref\n0 {len(objs)+1}\n0000000000 65535 f \n".encode() + "".join(f"{o:010d} 00000 n \n" for o in offs).encode()
    data += f"trailer\n<< /Size {len(objs)+1} /Root 1 0 R >>\nstartxref\n{x}\n%%EOF\n".encode()
    open(path, "wb").write(data)

lorem = "Questa riga serve solo a dare un po' di peso al file di prova. " * 6
epub(os.path.join(out, "kmtpfs Test - Libro di prova.epub"), "kmtpfs Test - Libro di prova", [
    ("Capitolo 1: Se leggi questo", ["Se questo libro compare sul Kindle, la copia tramite kmtpfs ha funzionato.", f"Creato dal kit di test il {stamp}."] + [lorem] * 40),
    ("Capitolo 2: Accenti e simboli", ["àèéìòù ÀÈÉÌÒÙ ç ß « » “ ” € — …", "Nome file con spazi e trattino per provare i percorsi."] + [lorem] * 40),
])
epub(os.path.join(out, "Prova accentata - perché è così.epub"), "Prova accentata - perché è così", [("Unico capitolo", ["Il nome di questo file contiene accenti (NFC/NFD)."])])
pdf(os.path.join(out, "kmtpfs Test - Documento PDF.pdf"), ["kmtpfs test kit", "Se leggi questo PDF sul Kindle, la copia ha funzionato.", f"Creato il {stamp}."])
with open(os.path.join(out, "grande-5MB.bin"), "wb") as f: f.write(os.urandom(5 * 1024 * 1024))
print("samples written to", out)
