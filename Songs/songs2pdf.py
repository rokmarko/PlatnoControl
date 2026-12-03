#!/usr/bin/env python3
"""Pretvori https://platno.hozana.si/songs.php (HTML) neposredno v PDF (brez LaTeX).

Uporaba:
    python3 songs2pdf.py                      # prenese URL, naredi seznam_pesmi.pdf
    python3 songs2pdf.py -f songs.html        # uporabi lokalno HTML datoteko
    python3 songs2pdf.py -c 4 -o pesmi.pdf    # 4 stolpci, drugo ime izhoda
    python3 songs2pdf.py --cookie "PHPSESSID=abc"   # ce je stran za prijavo
    python3 songs2pdf.py --font /pot/do/Font.ttf --font-bold /pot/do/Font-Bold.ttf

Potrebno: pip install reportlab  (+ TTF pisava s sumniki, privzeto DejaVu Sans).
"""
import argparse
import html
import re
import sys
import urllib.request
from pathlib import Path

URL = "https://platno.hozana.si/songs.php"
SKIP = ["Madžarske pesmi"]      # kategorije, ki jih izpustimo
LAST = ["Lastne pesmi"]         # kategorije, ki gredo na konec (v tem vrstnem redu)

TOKEN = re.compile(
    r'<div class="category-title">(.*?)</div>'
    r'|<td class="song-id">(.*?)</td>\s*<td class="song-title">(.*?)</td>',
    re.S,
)
PICTURE = re.compile(r'<span title="Slikovna pesem">.*?</span>', re.S)
TAGS = re.compile(r"<[^>]+>")


def fetch(url, cookie=None):
    req = urllib.request.Request(url, headers={"User-Agent": "Mozilla/5.0"})
    if cookie:
        req.add_header("Cookie", cookie)
    with urllib.request.urlopen(req, timeout=60) as r:
        return r.read().decode(r.headers.get_content_charset() or "utf-8")


def clean(s):
    """HTML -> navadno besedilo; oznako slikovne pesmi zamenja z ▣."""
    s = html.unescape(s)               # &lt;span..&gt; -> <span..>
    s = PICTURE.sub("▣", s)
    s = TAGS.sub("", s)
    return re.sub(r"\s+", " ", s).strip()


def parse(text):
    """Vrne seznam (kategorija, [(id, naslov), ...]) v izvirnem vrstnem redu."""
    cats, cur = [], None
    for m in TOKEN.finditer(text):
        if m.group(1) is not None:
            name = clean(m.group(1))
            name = re.sub(r"\s*\(\d+\)$", "", name)
            cur = (name, [])
            cats.append(cur)
        elif cur is not None:
            cur[1].append((clean(m.group(2)), clean(m.group(3))))
    return cats


def meta_date(text):
    m = re.search(r'<div class="meta">.*?(\d{1,2}\.\s*\d{1,2}\.\s*\d{4})', text, re.S)
    return m.group(1) if m else ""


FONT_CANDIDATES = [
    ("/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf", "/usr/share/fonts/truetype/dejavu/DejaVuSans-Bold.ttf"),
    ("/usr/share/fonts/dejavu/DejaVuSans.ttf", "/usr/share/fonts/dejavu/DejaVuSans-Bold.ttf"),
    ("/Library/Fonts/Arial Unicode.ttf", "/Library/Fonts/Arial Unicode.ttf"),
    ("C:/Windows/Fonts/arial.ttf", "C:/Windows/Fonts/arialbd.ttf"),
    ("DejaVuSans.ttf", "DejaVuSans-Bold.ttf"),
]


def build_pdf(cats, out, cols, date, font, font_bold, site="platno.hozana.si"):
    from reportlab.lib import colors
    from reportlab.lib.pagesizes import A4
    from reportlab.lib.styles import ParagraphStyle
    from reportlab.lib.units import mm
    from reportlab.pdfbase import pdfmetrics
    from reportlab.pdfbase.ttfonts import TTFont
    from reportlab.platypus import BaseDocTemplate, Frame, KeepTogether, PageTemplate, Paragraph, Table, TableStyle

    pdfmetrics.registerFont(TTFont("F", font))
    pdfmetrics.registerFont(TTFont("FB", font_bold))

    W, H = A4
    M, G, TOP, BOT = 12 * mm, 5 * mm, 16 * mm, 14 * mm
    cw = (W - 2 * M - (cols - 1) * G) / cols
    idw = 9.5 * mm

    def decorate(cv, doc):
        cv.setFont("F", 7)
        cv.setFillColor(colors.grey)
        cv.drawString(M, 8 * mm, f"Seznam vseh pesmi – {site} – {date}   (▣ = slikovna pesem)")
        cv.drawRightString(W - M, 8 * mm, f"Stran {doc.page}")
        cv.setStrokeColor(colors.lightgrey)
        cv.setLineWidth(0.4)
        for k in range(1, cols):
            x = M + k * cw + (k - 0.5) * G
            cv.line(x, BOT, x, H - TOP)

    doc = BaseDocTemplate(out, pagesize=A4, leftMargin=M, rightMargin=M, topMargin=TOP,
                          bottomMargin=BOT, title="Seznam vseh pesmi", author=site)
    frames = [Frame(M + k * (cw + G), BOT, cw, H - TOP - BOT, leftPadding=0, rightPadding=0,
                    topPadding=0, bottomPadding=0) for k in range(cols)]
    doc.addPageTemplates([PageTemplate(id="p", frames=frames, onPage=decorate)])

    hs = ParagraphStyle("h", fontName="FB", fontSize=9, leading=11, textColor=colors.white,
                        backColor=colors.HexColor("#333333"), borderPadding=(2, 3, 2, 3),
                        spaceBefore=6, spaceAfter=4)
    ts = ParagraphStyle("t", fontName="F", fontSize=7, leading=8.4)
    ns = ParagraphStyle("n", fontName="FB", fontSize=7, leading=8.4, alignment=2,
                        textColor=colors.HexColor("#555555"))
    esc = lambda x: x.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;")

    tstyle = TableStyle([
        ("VALIGN", (0, 0), (-1, -1), "TOP"),
        ("LEFTPADDING", (0, 0), (-1, -1), 0),
        ("RIGHTPADDING", (0, 0), (0, -1), 2 * mm),
        ("RIGHTPADDING", (1, 0), (1, -1), 0),
        ("TOPPADDING", (0, 0), (-1, -1), 0.6),
        ("BOTTOMPADDING", (0, 0), (-1, -1), 0.6),
        ("LINEBELOW", (0, 0), (-1, -1), 0.2, colors.HexColor("#dddddd")),
    ])

    def table(rows):
        data = [[Paragraph(esc(i), ns), Paragraph(esc(t), ts)] for i, t in rows]
        tb = Table(data, colWidths=[idw, cw - idw], splitByRow=1)
        tb.setStyle(tstyle)
        return tb

    # Naslov ostane skupaj samo s prvimi nekaj vrsticami (ne s celo tabelo),
    # sicer ReportLab celo kategorijo premakne v nov stolpec, ce ne gre v preostanek.
    KEEP = 3
    story = []
    for name, songs in cats:
        head = Paragraph(f"{esc(name)} ({len(songs)})", hs)
        story.append(KeepTogether([head, table(songs[:KEEP])]) if songs else head)
        if len(songs) > KEEP:
            story.append(table(songs[KEEP:]))
    doc.build(story)


def find_fonts(font, font_bold):
    if font:
        return font, font_bold or font
    for r, b in FONT_CANDIDATES:
        if Path(r).exists() and Path(b).exists():
            return r, b
    sys.exit("Napaka: ni najdene TTF pisave s šumniki. Podaj --font in --font-bold.")


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("-u", "--url", default=URL)
    ap.add_argument("-f", "--file", help="lokalna HTML datoteka namesto URL")
    ap.add_argument("-o", "--output", default="seznam_pesmi.pdf")
    ap.add_argument("-c", "--columns", type=int, default=3, help="stevilo stolpcev (privzeto 3)")
    ap.add_argument("--skip", action="append", default=None, help=f"izpusti kategorijo (privzeto {SKIP})")
    ap.add_argument("--last", action="append", default=None, help=f"kategorija na konec (privzeto {LAST})")
    ap.add_argument("--cookie", help='npr. "PHPSESSID=..." ce stran zahteva prijavo')
    ap.add_argument("--font", help="pot do TTF pisave (navadna)")
    ap.add_argument("--font-bold", help="pot do TTF pisave (krepka)")
    a = ap.parse_args()
    a.skip = SKIP if a.skip is None else a.skip
    a.last = LAST if a.last is None else a.last

    try:
        import reportlab  # noqa: F401
    except ImportError:
        sys.exit("Napaka: manjka reportlab -> pip install reportlab")

    text = Path(a.file).read_text(encoding="utf-8") if a.file else fetch(a.url, a.cookie)
    cats = [c for c in parse(text) if c[0] not in a.skip]
    cats.sort(key=lambda c: a.last.index(c[0]) + 1 if c[0] in a.last else 0)
    total = sum(len(s) for _, s in cats)
    if not total:
        sys.exit("Napaka: v HTML ni najdenih pesmi (morda je potrebna prijava -> --cookie).")
    m = re.search(r"Skupaj:\s*(\d+)", text)
    if m and not a.skip and int(m.group(1)) != total:
        print(f"Opozorilo: stran navaja {m.group(1)} pesmi, najdenih {total}.", file=sys.stderr)

    font, bold = find_fonts(a.font, a.font_bold)
    build_pdf(cats, a.output, a.columns, meta_date(text), font, bold)
    print(f"{total} pesmi v {len(cats)} kategorijah -> {a.output}")


if __name__ == "__main__":
    main()
