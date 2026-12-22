// The page audit `web_qa` evaluates in the browser (ADR 0422). One expression:
// a function of { selectors, touch } returning plain JSON. Everything here is
// read-only; anything it cannot measure it leaves out rather than guesses.
((opts) => {
  const root = document.documentElement;
  const body = document.body;
  const selOf = (el) => {
    if (!el || !el.tagName) return "";
    const s = el.tagName.toLowerCase();
    if (el.id) return s + "#" + el.id;
    const cls = typeof el.className === "string" ? el.className.trim().split(/\s+/).filter(Boolean).slice(0, 2) : [];
    return cls.length ? s + "." + cls.join(".") : s;
  };
  const textOf = (el, n) => (el.innerText || "").trim().replace(/\s+/g, " ").slice(0, n);
  // The layout viewport. innerWidth is the visual one, which a phone widens to
  // fit overflowing content, so it would hide the overflow.
  const iw = root.clientWidth || window.innerWidth || 0;
  const ih = root.clientHeight || window.innerHeight || 0;
  const sw = Math.max(root.scrollWidth || 0, body ? body.scrollWidth : 0);
  const sh = Math.max(root.scrollHeight || 0, body ? body.scrollHeight : 0);

  // The scheme that is not showing.
  const wanted = matchMedia("(prefers-color-scheme: dark)").matches ? "light" : "dark";
  const all = body ? Array.from(body.querySelectorAll("*")).slice(0, 6000) : [];
  const styles = new Map();
  const cs = (el) => {
    let s = styles.get(el);
    if (!s) styles.set(el, (s = getComputedStyle(el)));
    return s;
  };
  // Opacity multiplies down the tree; 0 anywhere hides the element.
  const opacities = new Map();
  const opacityOf = (el) => {
    if (!el || el === root) return 1;
    if (opacities.has(el)) return opacities.get(el);
    const o = parseFloat(cs(el).opacity || "1") * opacityOf(el.parentElement);
    opacities.set(el, o);
    return o;
  };
  const shown = (el) => {
    const s = cs(el);
    if (s.display === "none" || s.visibility !== "visible" || opacityOf(el) === 0) return false;
    const r = el.getBoundingClientRect();
    return r.width > 1 && r.height > 1;
  };
  const visible = all.filter(shown);
  const ownText = (el) => Array.from(el.childNodes).some((n) => n.nodeType === 3 && n.textContent.trim());
  const texts = visible.filter(ownText);

  const overflowOffenders = [];
  const contained = (el) => {
    for (let p = el.parentElement; p && p !== body && p !== root; p = p.parentElement) {
      if (cs(p).overflowX !== "visible") return true;
    }
    return false;
  };
  if (sw > iw + 1) {
    for (const el of visible) {
      const r = el.getBoundingClientRect();
      if (r.right > iw + 1 && !contained(el)) {
        overflowOffenders.push({ selector: selOf(el), right: Math.round(r.right), width: Math.round(r.width), overflowPx: Math.round(r.right - iw) });
        if (overflowOffenders.length >= 6) break;
      }
    }
  }

  const brokenImages = [];
  let missingAlt = 0;
  for (const img of document.querySelectorAll("img")) {
    if (img.complete && img.naturalWidth === 0 && brokenImages.length < 10) brokenImages.push(img.getAttribute("src") || "(no src)");
    if (!img.hasAttribute("alt")) missingAlt++;
  }

  const controls = visible.filter((el) => el.matches("button, a[href], input:not([type=hidden]), select, textarea, [role=button]"));
  const unlabeledInteractive = [];
  const smallTargets = [];
  for (const el of controls) {
    const labelled = el.getAttribute("aria-label") || el.getAttribute("aria-labelledby") || el.getAttribute("title") || el.getAttribute("placeholder") ||
      (el.labels && el.labels.length) || (el.innerText || "").trim() || el.querySelector("img[alt]:not([alt='']), svg title") || /^(submit|reset)$/.test(el.type || "");
    if (!labelled && unlabeledInteractive.length < 10) unlabeledInteractive.push(selOf(el));
    if (opts.touch && smallTargets.length < 8) {
      // WCAG 2.2 AA (2.5.8): 24px, or 24px clear of every other control. Links
      // inside a sentence and inputs with a label are exempt.
      const r = el.getBoundingClientRect();
      const small = (b) => b.width < 24 || b.height < 24;
      const cx = r.x + r.width / 2, cy = r.y + r.height / 2;
      const crowded = () => controls.some((o) => {
        if (o === el || o.contains(el) || el.contains(o)) return false;
        const b = o.getBoundingClientRect();
        const dx = Math.max(b.left - cx, 0, cx - b.right), dy = Math.max(b.top - cy, 0, cy - b.bottom);
        return Math.hypot(dx, dy) < 12 || (small(b) && Math.hypot(b.x + b.width / 2 - cx, b.y + b.height / 2 - cy) < 24);
      });
      const inSentence = cs(el).display === "inline" && el.parentElement && ownText(el.parentElement);
      if (!inSentence && !(el.labels && el.labels.length) && small(r) && crowded()) smallTargets.push(`${selOf(el)} "${textOf(el, 24)}" ${Math.round(r.width)}x${Math.round(r.height)}`);
    }
  }

  // Contrast. A canvas turns any CSS color (oklch, color-mix, …) into sRGB.
  const canvas = document.createElement("canvas");
  canvas.width = canvas.height = 1;
  const ctx = canvas.getContext("2d", { willReadFrequently: true });
  const colors = new Map();
  const rgba = (c) => {
    if (colors.has(c)) return colors.get(c);
    ctx.clearRect(0, 0, 1, 1);
    ctx.fillStyle = "#000";
    ctx.fillStyle = c;
    ctx.fillRect(0, 0, 1, 1);
    const d = ctx.getImageData(0, 0, 1, 1).data;
    const out = [d[0], d[1], d[2], d[3] / 255];
    colors.set(c, out);
    return out;
  };
  const over = (f, b, a) => [0, 1, 2].map((i) => f[i] * a + b[i] * (1 - a));
  const lum = (c) => {
    const [r, g, b] = c.map((v) => { v /= 255; return v <= 0.04045 ? v / 12.92 : ((v + 0.055) / 1.055) ** 2.4; });
    return 0.2126 * r + 0.7152 * g + 0.0722 * b;
  };
  const hex = (c) => "#" + c.slice(0, 3).map((v) => Math.round(v).toString(16).padStart(2, "0")).join("");
  const painted = (s) => s.backgroundImage !== "none" || rgba(s.backgroundColor)[3] > 0;
  // What may sit behind text without being its ancestor: any other box that
  // paints and overlaps it. Text over one of these is not judged.
  const layers = visible.filter((el) => /^(IMG|VIDEO|CANVAS|IFRAME|PICTURE|svg)$/.test(el.tagName) || (!el.ownerSVGElement && painted(cs(el))))
    .map((el) => [el, el.getBoundingClientRect()]);
  const pseudoPaints = (el) => ["::before", "::after"].some((p) => {
    const s = getComputedStyle(el, p);
    return s.content !== "none" && s.position === "absolute" && painted(s);
  });
  const backdrop = (el) => {
    const stack = [];
    for (let p = el; p; p = p.parentElement) {
      const s = cs(p);
      if (s.backgroundImage !== "none" || s.mixBlendMode !== "normal" || s.filter !== "none" || pseudoPaints(p)) return null;
      const c = rgba(s.backgroundColor);
      if (c[3] > 0) stack.push(c);
      if (c[3] === 1) break;
    }
    const scheme = cs(root).colorScheme;
    let base = scheme.includes("dark") && (!scheme.includes("light") || wanted === "light") ? [18, 18, 18] : [255, 255, 255];
    for (const c of stack.reverse()) base = over(c, base, c[3]);
    return base;
  };
  const lowContrast = [];
  const seen = new Set();
  let contrastSkipped = 0;
  for (const el of texts) {
    const s = cs(el);
    if (el.ownerSVGElement || parseFloat(s.webkitTextStrokeWidth) > 0) { contrastSkipped++; continue; }
    if (s.webkitTextFillColor !== s.color || s.backgroundClip === "text" || el.matches(":disabled, [aria-disabled=true]")) continue;
    const r = el.getBoundingClientRect();
    const covered = layers.some(([l, b]) => l !== el && !l.contains(el) && !el.contains(l) && b.left < r.right - 1 && b.right > r.left + 1 && b.top < r.bottom - 1 && b.bottom > r.top + 1);
    const bg = covered ? null : backdrop(el);
    if (!bg) { contrastSkipped++; continue; }
    const fg = rgba(s.color);
    const ink = over(fg, bg, fg[3] * opacityOf(el));
    const [hi, lo] = [lum(ink), lum(bg)].sort((a, b) => b - a);
    const ratio = (hi + 0.05) / (lo + 0.05);
    const px = parseFloat(s.fontSize);
    const need = px >= 24 || (px >= 18.66 && parseInt(s.fontWeight, 10) >= 700) ? 3 : 4.5;
    if (ratio >= need - 0.005) continue;
    const key = selOf(el) + hex(ink) + hex(bg);
    if (seen.has(key)) continue;
    seen.add(key);
    lowContrast.push({ r: ratio, t: `${selOf(el)} "${textOf(el, 32)}" ${ratio.toFixed(2)}:1, needs ${need}:1 (${hex(ink)} on ${hex(bg)}, ${px}px)` });
  }
  lowContrast.sort((a, b) => a.r - b.r);

  const clippedText = [];
  for (const el of texts) {
    const s = cs(el);
    if (clippedText.length >= 6) break;
    if (s.overflowX !== "visible" && s.overflowX !== "auto" && s.overflowX !== "scroll" && s.textOverflow !== "ellipsis" && el.scrollWidth > el.clientWidth + 1 && el.clientWidth > 1)
      clippedText.push(`${selOf(el)} "${textOf(el, 32)}" (${el.scrollWidth}px of text in ${el.clientWidth}px)`);
  }

  const headings = [];
  const headingIssues = [];
  let last = 0;
  let h1s = 0;
  for (const h of document.querySelectorAll("h1,h2,h3,h4,h5,h6")) {
    const level = +h.tagName[1];
    if (level === 1) h1s++;
    if (last && level > last + 1 && headingIssues.length < 4) headingIssues.push(`h${last} is followed by h${level} ("${textOf(h, 32)}")`);
    last = level;
    if (headings.length < 12) headings.push(`h${level} ${textOf(h, 60)}`);
  }
  if (h1s !== 1) headingIssues.unshift(h1s === 0 ? "no h1" : `${h1s} h1 elements`);

  // The visual vocabulary in use, most common first: a scale that drifted, or
  // a palette nobody chose, shows up here before it shows in a screenshot.
  const tally = (items, f) => {
    const m = new Map();
    for (const el of items) { const k = f(el); if (k) m.set(k, (m.get(k) || 0) + 1); }
    return { distinct: m.size, top: Array.from(m).sort((a, b) => b[1] - a[1]).slice(0, 8).map(([k, n]) => `${k} x${n}`) };
  };
  const family = (el) => cs(el).fontFamily.split(",")[0].trim().replace(/^["']|["']$/g, "");
  const inventory = {
    families: tally(texts, family),
    sizes: tally(texts, (el) => cs(el).fontSize),
    text: tally(texts, (el) => hex(rgba(cs(el).color))),
    backgrounds: tally([root, body, ...visible].filter(Boolean), (el) => { const c = rgba(cs(el).backgroundColor); return c[3] > 0 ? hex(c) + (c[3] < 1 ? `/${Math.round(c[3] * 100)}%` : "") : ""; }),
    radii: tally(visible, (el) => { const v = cs(el).borderTopLeftRadius; return v === "0px" ? "" : v; }),
  };

  // Rules the page has for the scheme that is not showing, and for motion.
  let otherScheme = false;
  let reducedMotion = false;
  const scan = (rules) => {
    for (const rule of rules) {
      const q = rule.media ? rule.media.mediaText : "";
      if (q.includes("prefers-color-scheme") && q.includes(wanted)) otherScheme = true;
      if (q.includes("prefers-reduced-motion")) reducedMotion = true;
      if (rule.cssRules) scan(rule.cssRules);
    }
  };
  for (const sheet of document.styleSheets) { try { scan(sheet.cssRules); } catch { /* cross-origin sheet */ } }
  const animated = document.getAnimations().length > 0 || visible.some((el) => cs(el).animationName !== "none");

  const selectorStyles = [];
  for (const q of opts.selectors || []) {
    try {
      const matches = document.querySelectorAll(q);
      if (!matches.length) { selectorStyles.push({ selector: q, count: 0 }); continue; }
      const el = matches[0];
      const s = cs(el);
      const r = el.getBoundingClientRect();
      selectorStyles.push({
        selector: q, count: matches.length, tag: el.tagName.toLowerCase(), text: textOf(el, 80), visible: shown(el),
        rect: { x: Math.round(r.x), y: Math.round(r.y + scrollY), w: Math.round(r.width), h: Math.round(r.height) },
        styles: {
          display: s.display, position: s.position, fontFamily: s.fontFamily, fontSize: s.fontSize, fontWeight: s.fontWeight,
          lineHeight: s.lineHeight, letterSpacing: s.letterSpacing, color: s.color, backgroundColor: s.backgroundColor,
          padding: s.padding, margin: s.margin, borderRadius: s.borderRadius, opacity: s.opacity,
        },
      });
    } catch (err) {
      selectorStyles.push({ selector: q, error: String(err.message || err).slice(0, 160) });
    }
  }

  const meta = document.querySelector("meta[name=viewport]");
  return {
    title: document.title || "", url: location.href,
    innerWidth: iw, innerHeight: ih, scrollWidth: sw, scrollHeight: sh,
    overflowX: sw > iw + 1, overflowOffenders,
    viewportMeta: !!meta && /width\s*=/.test(meta.content || ""),
    brokenImages, missingAlt, unlabeledInteractive, smallTargets,
    lowContrast: lowContrast.slice(0, 8).map((c) => c.t), lowContrastTotal: lowContrast.length, contrastSkipped,
    clippedText, headings, headingIssues, inventory,
    otherScheme: otherScheme ? wanted : "", motionUnguarded: animated && !reducedMotion,
    hiddenByOpacity: all.filter((el) => ownText(el) && cs(el).display !== "none" && opacityOf(el) === 0).length,
    selectorStyles,
  };
})
