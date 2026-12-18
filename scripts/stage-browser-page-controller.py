#!/usr/bin/env python3
"""Stage the pinned PageController with main-frame inspection and scoped scrolling."""

import argparse
import base64
import hashlib
import json
from pathlib import Path
import re
import tarfile


VERSION = "1.12.4"
INTEGRITY = "I8se6/QMhg1wMZp52fkX37xbv/lkUnBihtadcoZKOQ9xvL562/sd141mu5ANPGvaCosPlXxJQ3HGIwA2VM4bwQ=="
BROWSER_USE_REVISION = "d51b6e73daff7165fdd3e44debd667e7f5f7fdc5"
BROWSER_USE_NOTICE_HASH = "135c57671b0ee957669b05a0ca00cc06f645496d351e2e732832c6e276da9a5e"


def adapt(source: str) -> str:
    def replace(old: str, new: str) -> None:
        nonlocal source
        if source.count(old) != 1:
            raise SystemExit(f"Unexpected PageController release shape near {old[:80]!r}")
        source = source.replace(old, new)

    def remove_between(start: str, end: str) -> None:
        nonlocal source
        before, separator, remaining = source.partition(start)
        discarded, final, after = remaining.partition(end)
        if not separator or not final or not discarded:
            raise SystemExit(f"Missing PageController release section near {start[:80]!r}")
        source = before + end + after

    # The host owns navigation, highlighting and approval, and the inspector
    # should have no persistent listeners or executable page input.
    remove_between('window.addEventListener("popstate",', '//#endregion\n//#region src/dom/getPageInfo.ts')
    remove_between('\n\t/**\n\t* Initialize mask asynchronously', '\n\t/**\n\t* Get current page URL')
    remove_between('\n\t/**\n\t* Execute arbitrary JavaScript', '\n\t/**\n\t* Show the visual mask overlay')
    replace('\t\tpatchReact(this);\n\t\tif (config.enableMask) this.initMask();\n', '')
    replace('doHighlightElements: true,\n\t\tdebugMode: true,', 'doHighlightElements: false,\n\t\tdebugMode: false,')

    # Bound document traversal and only index controls selected by the host.
    # Copy labels and IDs instead of gathering the page's attributes wholesale.
    replace('let highlightIndex = 0;\n', '''let highlightIndex = 0;
\tlet inspectedNodes = 0;
\tconst nodeLimit = 720;
\tconst approvedControls = new Set(interactiveWhitelist);
''')
    replace('function buildDomTree(node, parentIframe = null, isParentHighlighted = false) {', '''function buildDomTree(node, parentIframe = null, isParentHighlighted = false, depth = 0) {
\t\tif (++inspectedNodes > nodeLimit || depth > 32) return null;
\t\tif (node?.nodeType === Node.ELEMENT_NODE && node.matches(
\t\t\t"iframe, frame, object, embed, script, style, template, noscript, [hidden], [inert], [contenteditable]"
\t\t)) return null;
\t\tif (node?.nodeType === Node.TEXT_NODE && node.parentElement?.closest("input, textarea, select")) return null;''')
    replace('const domElement = buildDomTree(child, parentIframe, false);', '''if (inspectedNodes >= nodeLimit) break;
\t\t\t\tconst domElement = buildDomTree(child, parentIframe, false, depth + 1);''')
    replace('const textContent = node.textContent?.trim();', 'const textContent = node.textContent?.slice(0, 384).trim();')
    remove_between('\t\tif (isInteractiveCandidate(node) ||', '\t\tlet nodeWasHighlighted = false;')
    replace('nodeData.isInteractive = isInteractiveElement(node);', '''nodeData.isInteractive = approvedControls.has(node);
\t\t\t\t\tif (nodeData.isInteractive) nodeData.attributes = Object.fromEntries(
\t\t\t\t\t\t["id", "type", "aria-label"].map(name => [name, (node.getAttribute(name) || "").slice(0, 160)])
\t\t\t\t\t);''')
    remove_between('\t\t\t\t\t/**\n\t\t\t\t\t* @edit make sure attributes', '\t\t\t\t}\n\t\t\t}\n\t\t}\n\t\tif (node.tagName) {')
    remove_between('\t\tif (node.tagName) {\n\t\t\tconst tagName', '\t\tif (nodeData.tagName === "a" &&')
    replace('\t\tif (nodeData.tagName === "a" &&', '''\t\tfor (const child of node.childNodes) {
\t\t\tif (inspectedNodes >= nodeLimit) break;
\t\t\tconst domElement = buildDomTree(child, parentIframe, nodeWasHighlighted || isParentHighlighted, depth + 1);
\t\t\tif (domElement) nodeData.children.push(domElement);
\t\t}
\t\tif (nodeData.tagName === "a" &&''')
    replace('var SEMANTIC_TAGS = /* @__PURE__ */ new Set([', '''var SEMANTIC_TAGS = /* @__PURE__ */ new Set([
\t"main", "section", "h1", "h2", "h3",''')

    # A document action stays on the document on either axis. The bridge handles
    # named regions separately so an approved region never falls back to an ancestor.
    remove_between('\n\tconst bigEnough = (el) => el.clientHeight', '\n\tif (el === document.scrollingElement || el === document.documentElement || el === document.body) {')
    replace('\tconst dy = scroll_amount;\n\tif (el === document.scrollingElement || el === document.documentElement || el === document.body) {', '''\tconst dy = scroll_amount;
\tconst el = document.scrollingElement || document.documentElement;
\tif (el === document.scrollingElement || el === document.documentElement || el === document.body) {''')
    replace('window.scrollBy(0, dy);', 'window.scrollBy({ top: dy, behavior: "instant" });')
    remove_between('\n\tconst bigEnough = (el) => el.clientWidth', '\n\tif (el === document.scrollingElement || el === document.documentElement || el === document.body) {')
    replace('\tconst dx = scroll_amount;\n\tif (el === document.scrollingElement || el === document.documentElement || el === document.body) {', '''\tconst dx = scroll_amount;
\tconst el = document.scrollingElement || document.documentElement;
\tif (el === document.scrollingElement || el === document.documentElement || el === document.body) {''')
    replace('window.scrollBy(dx, 0);', 'window.scrollBy({ left: dx, behavior: "instant" });')

    export = re.search(r'^export \{[^\n]+\};\s*//[#] sourceMappingURL=page-controller\.js\.map\s*$', source, re.M)
    if not export:
        raise SystemExit("Missing PageController module export")
    source = source[:export.start()]
    if re.search(r'\b(?:eval|import)\(', source):
        raise SystemExit("Unexpected executable input in the PageController adapter")
    return source


BRIDGE = '''
const scrollDirections = new Map([["up", [false, -1]], ["down", [false, 1]], ["left", [true, -1]], ["right", [true, 1]]]);
const scrollStep = span => Math.min(1000, Math.max(1, Math.floor(span * 0.8)));
const viewportBounds = () => {
    const viewport = window.visualViewport;
    const x = viewport?.offsetLeft ?? 0, y = viewport?.offsetTop ?? 0;
    return [x, y, x + (viewport?.width ?? window.innerWidth), y + (viewport?.height ?? window.innerHeight)];
};
const regionBounds = element => {
    const viewport = viewportBounds();
    let [left, top, right, bottom] = viewport;
    const bounds = element.getBoundingClientRect();
    left = Math.max(left, bounds.left); top = Math.max(top, bounds.top);
    right = Math.min(right, bounds.right); bottom = Math.min(bottom, bounds.bottom);
    let ancestor = element.parentElement;
    for (let depth = 0; ancestor; depth++, ancestor = ancestor.parentElement) {
        if (ancestor === document.body || ancestor === document.documentElement) break;
        if (depth >= 32) return null;
        const style = getComputedStyle(ancestor);
        const rect = ancestor.getBoundingClientRect();
        if (style.overflowX !== "visible") { left = Math.max(left, rect.left); right = Math.min(right, rect.right); }
        if (style.overflowY !== "visible") { top = Math.max(top, rect.top); bottom = Math.min(bottom, rect.bottom); }
    }
    if (left >= right || top >= bottom) return null;
    const width = viewport[2] - viewport[0], height = viewport[3] - viewport[1];
    return [(left - viewport[0]) / width, (top - viewport[1]) / height,
        (right - viewport[0]) / width, (bottom - viewport[1]) / height];
};
const describeRegion = element => {
    if (!(element instanceof HTMLElement) || element === document.scrollingElement || element === document.body ||
        element === document.documentElement || element.closest("[hidden],[inert],[aria-hidden='true'],[contenteditable],input,select,textarea")) return null;
    const style = getComputedStyle(element);
    if (style.visibility !== "visible" || style.opacity === "0" ||
        (element.checkVisibility && !element.checkVisibility({ checkOpacity: true, checkVisibilityCSS: true }))) return null;
    const scrollable = value => /^(auto|scroll|overlay)$/.test(value);
    const directions = [];
    if (scrollable(style.overflowY) && element.scrollHeight > element.clientHeight) directions.push("up", "down");
    if (scrollable(style.overflowX) && element.scrollWidth > element.clientWidth) directions.push("left", "right");
    const bounds = directions.length ? regionBounds(element) : null;
    if (!bounds) return null;
    const label = (element.getAttribute("aria-label") || "").trim().slice(0, 160) || element.id;
    return { label, directions, bounds };
};
let currentRegions = null;
const identifyRegion = (snapshot, id, direction) => {
    if (currentRegions?.snapshot !== snapshot) return null;
    const previous = currentRegions.entries.get(id);
    if (!previous || document.getElementById(id) !== previous.element) return null;
    const state = describeRegion(previous.element);
    return state?.label === previous.label && previous.directions.includes(direction) && state.directions.includes(direction)
        ? { element: previous.element, ...state } : null;
};
const inspect = async (ids, snapshot, includeRegions) => {
    const controls = ids.map(id => document.getElementById(id)).filter(Boolean);
    const controller = new PageController({ viewportExpansion: 0, keepSemanticTags: true, interactiveWhitelist: controls });
    try {
        const state = await controller.getBrowserState();
        const info = getPageInfo();
        const root = document.scrollingElement || document.documentElement;
        const horizontalRange = Math.max(0, root.scrollWidth - root.clientWidth);
        const offset = Math.min(horizontalRange, Math.max(0, window.scrollX + (getComputedStyle(root).direction === "rtl" ? horizontalRange : 0)));
        const entries = new Map();
        const regions = [];
        if (includeRegions) {
            const walker = document.createTreeWalker(document.body, NodeFilter.SHOW_ELEMENT);
            for (let inspected = 0; inspected < 512 && regions.length < 12; inspected++) {
                const element = walker.nextNode();
                if (!element) break;
                const id = element.id;
                if (!id || id.length > 128 || document.getElementById(id) !== element) continue;
                const region = describeRegion(element);
                if (!region) continue;
                const { label, directions } = region;
                regions.push({ id, label, directions });
                entries.set(id, { element, label, directions });
            }
        }
        currentRegions = { snapshot, entries };
        return { outline: state.content.slice(0, 4200), pageTop: Math.max(0, info.pixels_above),
            pageBelow: info.pixels_below, viewportHeight: info.viewport_height, pageLeft: offset,
            pageRight: horizontalRange - offset, viewportWidth: info.viewport_width, regions };
    } finally { controller.dispose(); }
};
const scrollPage = async direction => {
    const axis = scrollDirections.get(direction);
    if (!axis) return null;
    const [horizontal, sign] = axis;
    const property = horizontal ? "scrollX" : "scrollY";
    const viewport = window.visualViewport;
    const span = horizontal ? (viewport?.width ?? window.innerWidth) : (viewport?.height ?? window.innerHeight);
    const before = window[property];
    await (horizontal ? scrollHorizontally : scrollVertically)(sign * scrollStep(span), null);
    return window[property] - before;
};
const previewRegion = (snapshot, id, direction) => identifyRegion(snapshot, id, direction)?.label ?? null;
const scrollRegion = (snapshot, id, direction) => {
    const region = identifyRegion(snapshot, id, direction);
    currentRegions = null;
    if (!region) return null;
    const [horizontal, sign] = scrollDirections.get(direction);
    const { element, bounds } = region;
    const viewport = viewportBounds();
    const span = horizontal ? (bounds[2] - bounds[0]) * (viewport[2] - viewport[0]) : (bounds[3] - bounds[1]) * (viewport[3] - viewport[1]);
    const property = horizontal ? "scrollLeft" : "scrollTop";
    const before = element[property];
    element.scrollTo({ [horizontal ? "left" : "top"]: before + sign * scrollStep(span), behavior: "instant" });
    return { offset: element[property] - before, target: bounds };
};
Object.defineProperty(globalThis, "dshPageController", { value: Object.freeze({ inspect, scrollPage, previewRegion, scrollRegion }) });
'''


def stage(archive: Path, destination: Path) -> None:
    if base64.b64encode(hashlib.sha512(archive.read_bytes()).digest()).decode() != INTEGRITY:
        raise SystemExit("Unexpected PageController npm archive digest")
    with tarfile.open(archive, 'r:gz') as upstream:
        package = json.load(upstream.extractfile('package/package.json'))
        if (package['name'], package['version'], package['license']) != ('@page-agent/page-controller', VERSION, 'MIT'):
            raise SystemExit("Unexpected PageController package metadata")
        source = upstream.extractfile('package/dist/lib/page-controller.js').read().decode('utf-8')
        notice = upstream.extractfile('package/LICENSE').read()
    patched = adapt(source)
    notices = Path(__file__).resolve().parents[1] / 'Sources/DSHRuntime/Resources/PageController'
    browser_use_notice = (notices / 'BrowserUse-MIT.txt').read_bytes()
    if hashlib.sha256(browser_use_notice).hexdigest() != BROWSER_USE_NOTICE_HASH:
        raise SystemExit("Unexpected Browser Use license digest")
    destination.mkdir(parents=True, exist_ok=True)
    (destination / 'PageController.js').write_text('(() => {\n"use strict";\n' + patched + BRIDGE + '\n})();\n', encoding='utf-8')
    (destination / 'LICENSE.txt').write_bytes(notice)
    (destination / 'BrowserUse-MIT.txt').write_bytes(browser_use_notice)
    (destination / 'Source.txt').write_text(
        f'@page-agent/page-controller {VERSION} | MIT | sha512-{INTEGRITY}\n'
        f'https://registry.npmjs.org/@page-agent/page-controller/-/page-controller-{VERSION}.tgz\n'
        f'Browser Use DOM traversal origin | MIT | {BROWSER_USE_REVISION}\n'
        f'https://raw.githubusercontent.com/browser-use/browser-use/{BROWSER_USE_REVISION}/LICENSE\n', encoding='utf-8'
    )


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('archive', type=Path)
    parser.add_argument('destination', type=Path)
    options = parser.parse_args()
    stage(options.archive, options.destination)
