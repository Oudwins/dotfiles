// Added by nginx to every HTML page of the raw site. Inside the wrapper's
// iframe it turns clicks and text selections into comment anchors and draws
// the pins of the page's threads. It holds no rights: the toolbar on the
// artifacts site does everything else, and only ever trusts it for anchors.
(() => {
  if (window.parent === window || window.__artifactBridge) return;
  window.__artifactBridge = true;
  const APP = location.protocol + "//" + "__APP_HOST__";
  const send = (message) => window.parent.postMessage(message, APP);
  // The raw site's pages are /<id>/@<version>/<path>.
  const match = location.pathname.match(/^\/([^/]+)\/@(\d+)\/(.*)$/);
  if (!match) return;
  const [, id, version, rest] = match;
  const path = decodeURIComponent(rest);

  const host = document.createElement("artifact-comments");
  host.style.cssText = "position:absolute;top:0;left:0;width:0;height:0;z-index:2147483647;";
  const root = host.attachShadow({ mode: "closed" });
  root.innerHTML = `<style>
    .hl { position: absolute; background: rgb(245 166 35 / .28); border-bottom: 2px solid #f5a623; pointer-events: none; }
    .hl.on { background: rgb(82 168 255 / .3); border-color: #52a8ff; }
    .pin { position: absolute; width: 22px; height: 22px; margin: -22px 0 0 -2px; border-radius: 11px 11px 11px 2px;
      background: #52a8ff; color: #0a0a0a; font: 600 11px/22px system-ui, sans-serif; text-align: center;
      cursor: pointer; box-shadow: 0 2px 8px rgb(0 0 0 / .4); }
    .pin.resolved { background: #a1a1a1; }
    .pin.on { outline: 2px solid #ededed; }
    .hover { position: absolute; outline: 2px solid #52a8ff; outline-offset: 1px; pointer-events: none; border-radius: 2px; }
  </style><div id="layer"></div>`;
  const layer = root.getElementById("layer");
  document.documentElement.appendChild(host);

  let commenting = false;
  // Whether the last mouseup made a quote anchor, so its click doesn't make a pin.
  let quoted = false;
  let pins = [];
  let focused = null;

  // Unique enough path to an element: its id, or nth-of-type steps up to one.
  function selectorOf(element) {
    const parts = [];
    for (; element && element.nodeType === 1 && element !== document.documentElement; element = element.parentElement) {
      if (element.id && document.querySelectorAll("#" + CSS.escape(element.id)).length === 1) {
        parts.unshift("#" + CSS.escape(element.id));
        break;
      }
      let index = 1;
      for (let sibling = element.previousElementSibling; sibling; sibling = sibling.previousElementSibling) {
        if (sibling.localName === element.localName) index++;
      }
      parts.unshift(`${element.localName}:nth-of-type(${index})`);
    }
    return parts.join(" > ");
  }

  function labelOf(element) {
    const text = (element.innerText || element.textContent || "").trim().replace(/\s+/g, " ");
    return `<${element.localName}>` + (text ? ` "${text.slice(0, 60)}${text.length > 60 ? "…" : ""}"` : "");
  }

  // The page's text, as Range.toString() sees it, with where each node starts.
  function textIndex() {
    const nodes = [];
    let text = "";
    const walker = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT);
    for (let node; (node = walker.nextNode()); ) {
      if (host.contains(node)) continue;
      nodes.push({ node, start: text.length });
      text += node.data;
    }
    return { nodes, text };
  }

  function point(index, position, isEnd) {
    for (const entry of index.nodes) {
      const end = entry.start + entry.node.data.length;
      if (position < end || (isEnd && position === end)) return [entry.node, position - entry.start];
    }
    const last = index.nodes[index.nodes.length - 1];
    return [last.node, last.node.data.length];
  }

  // The occurrence of quote.exact whose surroundings best match its prefix and suffix.
  function findQuote(quote) {
    const index = textIndex();
    let best = -1;
    let bestScore = -1;
    for (let at = index.text.indexOf(quote.exact); at >= 0; at = index.text.indexOf(quote.exact, at + 1)) {
      let score = 0;
      const before = index.text.slice(0, at);
      const after = index.text.slice(at + quote.exact.length);
      while (score < (quote.prefix || "").length && before[before.length - 1 - score] === quote.prefix[quote.prefix.length - 1 - score]) score++;
      let suffix = 0;
      while (suffix < (quote.suffix || "").length && after[suffix] === quote.suffix[suffix]) suffix++;
      if (score + suffix > bestScore) {
        best = at;
        bestScore = score + suffix;
      }
    }
    if (best < 0) return null;
    const range = document.createRange();
    range.setStart(...point(index, best, false));
    range.setEnd(...point(index, best + quote.exact.length, true));
    return range;
  }

  function quoteAnchor(range) {
    const before = document.createRange();
    before.setStart(document.body, 0);
    before.setEnd(range.startContainer, range.startOffset);
    const start = before.toString().length;
    const exact = range.toString();
    const { text } = textIndex();
    const container = range.commonAncestorContainer;
    const element = container.nodeType === 1 ? container : container.parentElement;
    const rects = range.getClientRects();
    const last = rects[rects.length - 1] || range.getBoundingClientRect();
    return {
      path,
      selector: selectorOf(element),
      quote: {
        exact: exact.slice(0, 2000),
        prefix: text.slice(Math.max(0, start - 32), start),
        suffix: text.slice(start + exact.length, start + exact.length + 32),
      },
      doc: { x: Math.round(last.right + scrollX), y: Math.round(last.top + scrollY) },
      label: `"${exact.trim().replace(/\s+/g, " ").slice(0, 80)}"`,
    };
  }

  // Where a thread's anchor is on this page: highlight rectangles and a pin
  // point, in document coordinates, or null when it can't be found.
  function place(pin) {
    const anchor = pin.anchor || {};
    if (anchor.quote && anchor.quote.exact) {
      const range = findQuote(anchor.quote);
      const rects = range ? [...range.getClientRects()].filter((r) => r.width || r.height) : [];
      if (rects.length) {
        const last = rects[rects.length - 1];
        return {
          rects: rects.map((r) => ({ left: r.left + scrollX, top: r.top + scrollY, width: r.width, height: r.height })),
          at: { x: last.right + scrollX, y: last.top + scrollY },
        };
      }
      return null;
    }
    let element = null;
    try {
      element = anchor.selector ? document.querySelector(anchor.selector) : null;
    } catch {}
    if (element) {
      const r = element.getBoundingClientRect();
      if (r.width || r.height) {
        const at = anchor.pin || { x: 0, y: 0 };
        return { rects: [], at: { x: r.left + scrollX + r.width * at.x, y: r.top + scrollY + r.height * at.y } };
      }
    }
    // The page may have changed since; trust coordinates only on the same version.
    if (pin.sameVersion && anchor.doc) return { rects: [], at: { x: anchor.doc.x, y: anchor.doc.y } };
    return null;
  }

  function box(className, left, top, width, height) {
    const element = document.createElement("div");
    element.className = className;
    Object.assign(element.style, { left: left + "px", top: top + "px", width: width + "px", height: height + "px" });
    layer.appendChild(element);
    return element;
  }

  let hover = null;
  let reported = null;
  function draw() {
    layer.replaceChildren();
    hover = null;
    const placed = [];
    for (const pin of pins) {
      const where = place(pin);
      if (!where) continue;
      placed.push(pin.id);
      const on = pin.id === focused;
      for (const r of where.rects) box("hl" + (on ? " on" : ""), r.left, r.top, r.width, r.height);
      const marker = box("pin" + (pin.resolved ? " resolved" : "") + (on ? " on" : ""), where.at.x, where.at.y);
      marker.textContent = pin.n;
      marker.title = "Open comment #" + pin.n;
      marker.addEventListener("click", (event) => {
        event.stopPropagation();
        send({ type: "open", id: pin.id });
      });
    }
    // Pages that keep changing redraw often; the toolbar only needs news.
    if (placed.join() !== reported) send({ type: "placed", ids: placed });
    reported = placed.join();
  }

  let scheduled = false;
  function redraw() {
    if (scheduled) return;
    scheduled = true;
    requestAnimationFrame(() => {
      scheduled = false;
      draw();
    });
  }

  function setMode(on) {
    commenting = on;
    // A selection made before isn't a comment.
    if (on) getSelection().removeAllRanges();
    document.documentElement.style.cursor = on ? "crosshair" : "";
    if (!on && hover) hover.remove();
  }

  const ours = (event) => event.target === host;

  document.addEventListener(
    "mousemove",
    (event) => {
      if (!commenting || ours(event) || !(event.target instanceof Element)) return;
      const r = event.target.getBoundingClientRect();
      if (hover) hover.remove();
      hover = box("hover", r.left + scrollX, r.top + scrollY, r.width, r.height);
    },
    true,
  );
  document.addEventListener(
    "mouseup",
    () => {
      quoted = false;
      if (!commenting) return;
      const selection = getSelection();
      if (!selection || selection.isCollapsed || !selection.toString().trim()) return;
      send({ type: "anchor", anchor: quoteAnchor(selection.getRangeAt(0)) });
      selection.removeAllRanges();
      quoted = true;
    },
    true,
  );
  document.addEventListener(
    "click",
    (event) => {
      if (!commenting || ours(event)) return;
      // Links and buttons don't act while commenting.
      event.preventDefault();
      event.stopPropagation();
      if (quoted) return;
      const element = event.target instanceof Element ? event.target : event.target.parentElement;
      const r = element.getBoundingClientRect();
      send({
        type: "anchor",
        anchor: {
          path,
          selector: selectorOf(element),
          pin: { x: r.width ? (event.clientX - r.left) / r.width : 0, y: r.height ? (event.clientY - r.top) / r.height : 0 },
          doc: { x: Math.round(event.pageX), y: Math.round(event.pageY) },
          label: labelOf(element),
        },
      });
    },
    true,
  );
  document.addEventListener("keydown", (event) => {
    if (commenting && event.key === "Escape") {
      setMode(false);
      send({ type: "mode", on: false });
    }
  });

  window.addEventListener("message", (event) => {
    if (event.source !== window.parent || event.origin !== APP) return;
    const message = event.data || {};
    if (message.type === "mode") setMode(!!message.on);
    if (message.type === "pins") {
      pins = message.pins || [];
      redraw();
    }
    if (message.type === "focus") {
      focused = message.id;
      draw();
      const marker = [...layer.querySelectorAll(".pin")].find((element) => element.classList.contains("on"));
      if (marker) marker.scrollIntoView({ block: "center", behavior: "smooth" });
    }
  });

  window.addEventListener("resize", redraw);
  window.addEventListener("load", redraw);
  // On a page with nothing in its body, this script lands in <head>, before there is one.
  const start = () => {
    new ResizeObserver(redraw).observe(document.body);
    new MutationObserver(redraw).observe(document.body, { childList: true, subtree: true, characterData: true });
    send({ type: "ready", id, version: Number(version), path });
  };
  if (document.body) start();
  else document.addEventListener("DOMContentLoaded", start);
})();
