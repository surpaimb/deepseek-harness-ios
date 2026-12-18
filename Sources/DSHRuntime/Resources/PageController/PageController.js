(() => {
"use strict";
//#region \0rolldown/runtime.js
var __defProp = Object.defineProperty;
var __exportAll = (all, no_symbols) => {
	let target = {};
	for (var name in all) __defProp(target, name, {
		get: all[name],
		enumerable: true
	});
	if (!no_symbols) __defProp(target, Symbol.toStringTag, { value: "Module" });
	return target;
};
//#endregion
//#region src/utils/index.ts
function isHTMLElement(el) {
	return !!el && el.nodeType === 1;
}
function isInputElement(el) {
	return el?.nodeType === 1 && el.tagName === "INPUT";
}
function isTextAreaElement(el) {
	return el?.nodeType === 1 && el.tagName === "TEXTAREA";
}
function isSelectElement(el) {
	return el?.nodeType === 1 && el.tagName === "SELECT";
}
function isAnchorElement(el) {
	return el?.nodeType === 1 && el.tagName === "A";
}
/** Iframe offset for translating element coordinates to top-frame viewport. */
function getIframeOffset(element) {
	const frame = element.ownerDocument.defaultView?.frameElement;
	if (!frame) return {
		x: 0,
		y: 0
	};
	const rect = frame.getBoundingClientRect();
	return {
		x: rect.left,
		y: rect.top
	};
}
/**
* Get native value setter from the element's own prototype (iframe-safe).
* @note for React
*/
function getNativeValueSetter(element) {
	return Object.getOwnPropertyDescriptor(Object.getPrototypeOf(element), "value").set;
}
async function waitFor(seconds) {
	await new Promise((resolve) => setTimeout(resolve, seconds * 1e3));
}
/**
* Move the visual pointer to a position within an element.
* @param x - x coordinate in the element's document viewport
* @param y - y coordinate in the element's document viewport
*/
async function movePointerToElement(element, x, y) {
	const offset = getIframeOffset(element);
	window.dispatchEvent(new CustomEvent("PageAgent::MovePointerTo", { detail: {
		x: x + offset.x,
		y: y + offset.y
	} }));
	await waitFor(.3);
}
async function clickPointer() {
	window.dispatchEvent(new CustomEvent("PageAgent::ClickPointer"));
}
async function enablePassThrough() {
	window.dispatchEvent(new CustomEvent("PageAgent::EnablePassThrough"));
}
async function disablePassThrough() {
	window.dispatchEvent(new CustomEvent("PageAgent::DisablePassThrough"));
}
//#endregion
//#region src/actions.ts
/**
* Get the HTMLElement by index from a selectorMap.
* @private Internal method, subject to change at any time.
*/
function getElementByIndex(selectorMap, index) {
	const interactiveNode = selectorMap.get(index);
	if (!interactiveNode) throw new Error(`No interactive element found at index ${index}`);
	const element = interactiveNode.ref;
	if (!element) throw new Error(`Element at index ${index} does not have a reference`);
	if (!isHTMLElement(element)) throw new Error(`Element at index ${index} is not an HTMLElement`);
	return element;
}
var lastClickedElement = null;
function blurLastClickedElement() {
	if (lastClickedElement) {
		lastClickedElement.dispatchEvent(new PointerEvent("pointerout", { bubbles: true }));
		lastClickedElement.dispatchEvent(new PointerEvent("pointerleave", { bubbles: false }));
		lastClickedElement.dispatchEvent(new MouseEvent("mouseout", { bubbles: true }));
		lastClickedElement.dispatchEvent(new MouseEvent("mouseleave", { bubbles: false }));
		lastClickedElement.blur();
		lastClickedElement = null;
	}
}
/**
* Simulate a full click following W3C Pointer Events + UI Events spec order:
* pointerover/enter → mouseover/enter → pointerdown → mousedown → [focus] →
* pointerup → mouseup → click
*
* @private Internal method, subject to change at any time.
*/
async function clickElement(element) {
	blurLastClickedElement();
	lastClickedElement = element;
	await scrollIntoViewIfNeeded(element);
	const frame = element.ownerDocument.defaultView?.frameElement;
	if (frame) await scrollIntoViewIfNeeded(frame);
	const rect = element.getBoundingClientRect();
	const x = rect.left + rect.width / 2;
	const y = rect.top + rect.height / 2;
	await movePointerToElement(element, x, y);
	await clickPointer();
	await waitFor(.1);
	const doc = element.ownerDocument;
	await enablePassThrough();
	const hitTarget = doc.elementFromPoint(x, y);
	await disablePassThrough();
	const target = hitTarget instanceof HTMLElement && element.contains(hitTarget) ? hitTarget : element;
	const pointerOpts = {
		bubbles: true,
		cancelable: true,
		clientX: x,
		clientY: y,
		pointerType: "mouse"
	};
	const mouseOpts = {
		bubbles: true,
		cancelable: true,
		clientX: x,
		clientY: y,
		button: 0
	};
	target.dispatchEvent(new PointerEvent("pointerover", pointerOpts));
	target.dispatchEvent(new PointerEvent("pointerenter", {
		...pointerOpts,
		bubbles: false
	}));
	target.dispatchEvent(new MouseEvent("mouseover", mouseOpts));
	target.dispatchEvent(new MouseEvent("mouseenter", {
		...mouseOpts,
		bubbles: false
	}));
	target.dispatchEvent(new PointerEvent("pointerdown", pointerOpts));
	target.dispatchEvent(new MouseEvent("mousedown", mouseOpts));
	element.focus({ preventScroll: true });
	target.dispatchEvent(new PointerEvent("pointerup", pointerOpts));
	target.dispatchEvent(new MouseEvent("mouseup", mouseOpts));
	target.click();
	await waitFor(.2);
}
/**
* @private Internal method, subject to change at any time.
*/
async function inputTextElement(element, text) {
	const isContentEditable = element.isContentEditable;
	if (!isInputElement(element) && !isTextAreaElement(element) && !isContentEditable) throw new Error("Element is not an input, textarea, or contenteditable");
	await clickElement(element);
	if (isContentEditable) {
		if (element.dispatchEvent(new InputEvent("beforeinput", {
			bubbles: true,
			cancelable: true,
			inputType: "deleteContent"
		}))) {
			element.innerText = "";
			element.dispatchEvent(new InputEvent("input", {
				bubbles: true,
				inputType: "deleteContent"
			}));
		}
		if (element.dispatchEvent(new InputEvent("beforeinput", {
			bubbles: true,
			cancelable: true,
			inputType: "insertText",
			data: text
		}))) {
			element.innerText = text;
			element.dispatchEvent(new InputEvent("input", {
				bubbles: true,
				inputType: "insertText",
				data: text
			}));
		}
		if (!(element.innerText.trim() === text.trim())) {
			element.focus();
			const doc = element.ownerDocument;
			const selection = (doc.defaultView || window).getSelection();
			const range = doc.createRange();
			range.selectNodeContents(element);
			selection?.removeAllRanges();
			selection?.addRange(range);
			doc.execCommand("delete", false);
			doc.execCommand("insertText", false, text);
		}
		element.dispatchEvent(new Event("change", { bubbles: true }));
		element.blur();
	} else getNativeValueSetter(element).call(element, text);
	if (!isContentEditable) element.dispatchEvent(new Event("input", { bubbles: true }));
	await waitFor(.1);
}
/**
* @todo browser-use version is very complex and supports menu tags, need to follow up
* @private Internal method, subject to change at any time.
*/
async function selectOptionElement(selectElement, optionText) {
	if (!isSelectElement(selectElement)) throw new Error("Element is not a select element");
	const option = Array.from(selectElement.options).find((opt) => opt.textContent?.trim() === optionText.trim());
	if (!option) throw new Error(`Option with text "${optionText}" not found in select element`);
	selectElement.value = option.value;
	selectElement.dispatchEvent(new Event("change", { bubbles: true }));
	await waitFor(.1);
}
/**
* @private Internal method, subject to change at any time.
*/
async function scrollIntoViewIfNeeded(element) {
	const el = element;
	if (typeof el.scrollIntoViewIfNeeded === "function") el.scrollIntoViewIfNeeded();
	else element.scrollIntoView({
		behavior: "auto",
		block: "center",
		inline: "nearest"
	});
}
async function scrollVertically(scroll_amount, element) {
	if (element) {
		const targetElement = element;
		let currentElement = targetElement;
		let scrollSuccess = false;
		let scrolledElement = null;
		let scrollDelta = 0;
		let attempts = 0;
		const dy = scroll_amount;
		while (currentElement && attempts < 10) {
			const computedStyle = window.getComputedStyle(currentElement);
			const hasScrollableY = /(auto|scroll|overlay)/.test(computedStyle.overflowY) || computedStyle.scrollbarWidth && computedStyle.scrollbarWidth !== "auto" || computedStyle.scrollbarGutter && computedStyle.scrollbarGutter !== "auto";
			const canScrollVertically = currentElement.scrollHeight > currentElement.clientHeight;
			if (hasScrollableY && canScrollVertically) {
				const beforeScroll = currentElement.scrollTop;
				const maxScroll = currentElement.scrollHeight - currentElement.clientHeight;
				let scrollAmount = dy / 3;
				if (scrollAmount > 0) scrollAmount = Math.min(scrollAmount, maxScroll - beforeScroll);
				else scrollAmount = Math.max(scrollAmount, -beforeScroll);
				currentElement.scrollTop = beforeScroll + scrollAmount;
				const actualScrollDelta = currentElement.scrollTop - beforeScroll;
				if (Math.abs(actualScrollDelta) > .5) {
					scrollSuccess = true;
					scrolledElement = currentElement;
					scrollDelta = actualScrollDelta;
					break;
				}
			}
			if (currentElement === document.body || currentElement === document.documentElement) break;
			currentElement = currentElement.parentElement;
			attempts++;
		}
		if (scrollSuccess) return `Scrolled container (${scrolledElement?.tagName}) by ${scrollDelta}px`;
		else return `No scrollable container found for element (${targetElement.tagName})`;
	}
	const dy = scroll_amount;
	const el = document.scrollingElement || document.documentElement;
	if (el === document.scrollingElement || el === document.documentElement || el === document.body) {
		const scrollBefore = window.scrollY;
		const scrollMax = document.documentElement.scrollHeight - window.innerHeight;
		window.scrollBy({ top: dy, behavior: "instant" });
		const scrollAfter = window.scrollY;
		const scrolled = scrollAfter - scrollBefore;
		if (Math.abs(scrolled) < 1) return dy > 0 ? `⚠️ Already at the bottom of the page, cannot scroll down further.` : `⚠️ Already at the top of the page, cannot scroll up further.`;
		const reachedBottom = dy > 0 && scrollAfter >= scrollMax - 1;
		const reachedTop = dy < 0 && scrollAfter <= 1;
		if (reachedBottom) return `✅ Scrolled page by ${scrolled}px. Reached the bottom of the page.`;
		if (reachedTop) return `✅ Scrolled page by ${scrolled}px. Reached the top of the page.`;
		return `✅ Scrolled page by ${scrolled}px.`;
	} else {
		const warningMsg = `The document is not scrollable. Falling back to container scroll.`;
		console.log(`[PageController] ${warningMsg}`);
		const scrollBefore = el.scrollTop;
		const scrollMax = el.scrollHeight - el.clientHeight;
		el.scrollBy({
			top: dy,
			behavior: "smooth"
		});
		await waitFor(.1);
		const scrollAfter = el.scrollTop;
		const scrolled = scrollAfter - scrollBefore;
		if (Math.abs(scrolled) < 1) return dy > 0 ? `⚠️ ${warningMsg} Already at the bottom of container (${el.tagName}), cannot scroll down further.` : `⚠️ ${warningMsg} Already at the top of container (${el.tagName}), cannot scroll up further.`;
		const reachedBottom = dy > 0 && scrollAfter >= scrollMax - 1;
		const reachedTop = dy < 0 && scrollAfter <= 1;
		if (reachedBottom) return `✅ ${warningMsg} Scrolled container (${el.tagName}) by ${scrolled}px. Reached the bottom.`;
		if (reachedTop) return `✅ ${warningMsg} Scrolled container (${el.tagName}) by ${scrolled}px. Reached the top.`;
		return `✅ ${warningMsg} Scrolled container (${el.tagName}) by ${scrolled}px.`;
	}
}
async function scrollHorizontally(scroll_amount, element) {
	if (element) {
		const targetElement = element;
		let currentElement = targetElement;
		let scrollSuccess = false;
		let scrolledElement = null;
		let scrollDelta = 0;
		let attempts = 0;
		const dx = scroll_amount;
		while (currentElement && attempts < 10) {
			const computedStyle = window.getComputedStyle(currentElement);
			const hasScrollableX = /(auto|scroll|overlay)/.test(computedStyle.overflowX) || computedStyle.scrollbarWidth && computedStyle.scrollbarWidth !== "auto" || computedStyle.scrollbarGutter && computedStyle.scrollbarGutter !== "auto";
			const canScrollHorizontally = currentElement.scrollWidth > currentElement.clientWidth;
			if (hasScrollableX && canScrollHorizontally) {
				const beforeScroll = currentElement.scrollLeft;
				const maxScroll = currentElement.scrollWidth - currentElement.clientWidth;
				let scrollAmount = dx / 3;
				if (scrollAmount > 0) scrollAmount = Math.min(scrollAmount, maxScroll - beforeScroll);
				else scrollAmount = Math.max(scrollAmount, -beforeScroll);
				currentElement.scrollLeft = beforeScroll + scrollAmount;
				const actualScrollDelta = currentElement.scrollLeft - beforeScroll;
				if (Math.abs(actualScrollDelta) > .5) {
					scrollSuccess = true;
					scrolledElement = currentElement;
					scrollDelta = actualScrollDelta;
					break;
				}
			}
			if (currentElement === document.body || currentElement === document.documentElement) break;
			currentElement = currentElement.parentElement;
			attempts++;
		}
		if (scrollSuccess) return `Scrolled container (${scrolledElement?.tagName}) horizontally by ${scrollDelta}px`;
		else return `No horizontally scrollable container found for element (${targetElement.tagName})`;
	}
	const dx = scroll_amount;
	const el = document.scrollingElement || document.documentElement;
	if (el === document.scrollingElement || el === document.documentElement || el === document.body) {
		const scrollBefore = window.scrollX;
		const scrollMax = document.documentElement.scrollWidth - window.innerWidth;
		window.scrollBy({ left: dx, behavior: "instant" });
		const scrollAfter = window.scrollX;
		const scrolled = scrollAfter - scrollBefore;
		if (Math.abs(scrolled) < 1) return dx > 0 ? `⚠️ Already at the right edge of the page, cannot scroll right further.` : `⚠️ Already at the left edge of the page, cannot scroll left further.`;
		const reachedRight = dx > 0 && scrollAfter >= scrollMax - 1;
		const reachedLeft = dx < 0 && scrollAfter <= 1;
		if (reachedRight) return `✅ Scrolled page by ${scrolled}px. Reached the right edge of the page.`;
		if (reachedLeft) return `✅ Scrolled page by ${scrolled}px. Reached the left edge of the page.`;
		return `✅ Scrolled page horizontally by ${scrolled}px.`;
	} else {
		const warningMsg = `The document is not scrollable. Falling back to container scroll.`;
		console.log(`[PageController] ${warningMsg}`);
		const scrollBefore = el.scrollLeft;
		const scrollMax = el.scrollWidth - el.clientWidth;
		el.scrollBy({
			left: dx,
			behavior: "smooth"
		});
		await waitFor(.1);
		const scrollAfter = el.scrollLeft;
		const scrolled = scrollAfter - scrollBefore;
		if (Math.abs(scrolled) < 1) return dx > 0 ? `⚠️ ${warningMsg} Already at the right edge of container (${el.tagName}), cannot scroll right further.` : `⚠️ ${warningMsg} Already at the left edge of container (${el.tagName}), cannot scroll left further.`;
		const reachedRight = dx > 0 && scrollAfter >= scrollMax - 1;
		const reachedLeft = dx < 0 && scrollAfter <= 1;
		if (reachedRight) return `✅ ${warningMsg} Scrolled container (${el.tagName}) by ${scrolled}px. Reached the right edge.`;
		if (reachedLeft) return `✅ ${warningMsg} Scrolled container (${el.tagName}) by ${scrolled}px. Reached the left edge.`;
		return `✅ ${warningMsg} Scrolled container (${el.tagName}) horizontally by ${scrolled}px.`;
	}
}
//#endregion
//#region src/dom/dom_tree/index.js
/**
* @file port from browser-use
* @see https://github.com/browser-use/browser-use/commits/main/browser_use/dom/dom_tree/index.js
* @match 0.5.9 d51b6e73daff7165fdd3e44debd667e7f5f7fdc5
*
* search @edit for all the changed lines.
*
* @edit export
* @edit add interactiveBlacklist interactiveWhitelist
* @edit adjustable opacity
* @edit direct dom ref
* @edit @workaround input.checked
* @edit smaller zIndex for highlight
* @edit no need for xpath
* @edit add `extra` field for extra data
* @edit scrollable element detection
* @edit add `data-browser-use-ignore` attribute
* @edit improve `sampleRect`, filter out rects with 0 area
* @edit exclude aria-hidden elements
* @edit make sure attributes exist for interactive candidates.
* @edit fix "aria-*" attributes check
*/
var dom_tree_default = (args = {
	doHighlightElements: true,
	focusHighlightIndex: -1,
	viewportExpansion: 0,
	debugMode: false,
	/**
	* @edit
	*/
	/** @type {Element[]} */
	interactiveBlacklist: [],
	/** @type {Element[]} */
	interactiveWhitelist: [],
	highlightOpacity: .1,
	highlightLabelOpacity: .5
}) => {
	/**
	* @edit
	*/
	const { interactiveBlacklist, interactiveWhitelist, highlightOpacity, highlightLabelOpacity } = args;
	const { doHighlightElements, focusHighlightIndex, viewportExpansion, debugMode } = args;
	let highlightIndex = 0;
	let inspectedNodes = 0;
	const nodeLimit = 720;
	const approvedControls = new Set(interactiveWhitelist);
	/**
	* @edit add `extra` field for extra data
	*/
	const extraData = /* @__PURE__ */ new WeakMap();
	function addExtraData(element, data) {
		if (!element || element.nodeType !== Node.ELEMENT_NODE) return;
		extraData.set(element, {
			...extraData.get(element),
			...data
		});
	}
	const DOM_CACHE = {
		boundingRects: /* @__PURE__ */ new WeakMap(),
		clientRects: /* @__PURE__ */ new WeakMap(),
		computedStyles: /* @__PURE__ */ new WeakMap(),
		clearCache: () => {
			DOM_CACHE.boundingRects = /* @__PURE__ */ new WeakMap();
			DOM_CACHE.clientRects = /* @__PURE__ */ new WeakMap();
			DOM_CACHE.computedStyles = /* @__PURE__ */ new WeakMap();
		}
	};
	/**
	* Gets the cached bounding rect for an element.
	*
	* @param {HTMLElement} element - The element to get the bounding rect for.
	* @returns {DOMRect | null} The cached bounding rect, or null if the element is not found.
	*/
	function getCachedBoundingRect(element) {
		if (!element) return null;
		if (DOM_CACHE.boundingRects.has(element)) return DOM_CACHE.boundingRects.get(element);
		const rect = element.getBoundingClientRect();
		if (rect) DOM_CACHE.boundingRects.set(element, rect);
		return rect;
	}
	/**
	* Gets the cached computed style for an element.
	*
	* @param {HTMLElement} element - The element to get the computed style for.
	* @returns {CSSStyleDeclaration | null} The cached computed style, or null if the element is not found.
	*/
	function getCachedComputedStyle(element) {
		if (!element) return null;
		if (DOM_CACHE.computedStyles.has(element)) return DOM_CACHE.computedStyles.get(element);
		const style = window.getComputedStyle(element);
		if (style) DOM_CACHE.computedStyles.set(element, style);
		return style;
	}
	/**
	* Gets the cached client rects for an element.
	*
	* @param {HTMLElement} element - The element to get the client rects for.
	* @returns {DOMRectList | null} The cached client rects, or null if the element is not found.
	*/
	function getCachedClientRects(element) {
		if (!element) return null;
		if (DOM_CACHE.clientRects.has(element)) return DOM_CACHE.clientRects.get(element);
		const rects = element.getClientRects();
		if (rects) DOM_CACHE.clientRects.set(element, rects);
		return rects;
	}
	/**
	* Hash map of DOM nodes indexed by their highlight index.
	*
	* @type {Object<string, any>}
	*/
	const DOM_HASH_MAP = {};
	const ID = { current: 0 };
	const HIGHLIGHT_CONTAINER_ID = "playwright-highlight-container";
	/**
	* Highlights an element in the DOM and returns the index of the next element.
	*
	* @param {HTMLElement} element - The element to highlight.
	* @param {number} index - The index of the element.
	* @param {HTMLElement | null} parentIframe - The parent iframe node.
	* @returns {number} The index of the next element.
	*/
	function highlightElement(element, index, parentIframe = null) {
		if (!element) return index;
		const overlays = [];
		/**
		* @type {HTMLElement | null}
		*/
		let label = null;
		let labelWidth = 20;
		let labelHeight = 16;
		let cleanupFn = null;
		try {
			let container = document.getElementById(HIGHLIGHT_CONTAINER_ID);
			if (!container) {
				container = document.createElement("div");
				container.id = HIGHLIGHT_CONTAINER_ID;
				container.style.position = "fixed";
				container.style.pointerEvents = "none";
				container.style.top = "0";
				container.style.left = "0";
				container.style.width = "100%";
				container.style.height = "100%";
				/**
				* @edit smaller zIndex for highlight
				*/
				container.style.zIndex = "2147483640";
				container.style.backgroundColor = "transparent";
				document.body.appendChild(container);
			}
			const rects = element.getClientRects();
			if (!rects || rects.length === 0) return index;
			const colors = [
				"#FF0000",
				"#00FF00",
				"#0000FF",
				"#FFA500",
				"#800080",
				"#008080",
				"#FF69B4",
				"#4B0082",
				"#FF4500",
				"#2E8B57",
				"#DC143C",
				"#4682B4"
			];
			let baseColor = colors[index % colors.length];
			/**
			* @edit adjustable opacity
			*/
			const backgroundColor = baseColor + Math.floor(highlightOpacity * 255).toString(16).padStart(2, "0");
			baseColor = baseColor + Math.floor(highlightLabelOpacity * 255).toString(16).padStart(2, "0");
			let iframeOffset = {
				x: 0,
				y: 0
			};
			if (parentIframe) {
				const iframeRect = parentIframe.getBoundingClientRect();
				iframeOffset.x = iframeRect.left;
				iframeOffset.y = iframeRect.top;
			}
			const fragment = document.createDocumentFragment();
			for (const rect of rects) {
				if (rect.width === 0 || rect.height === 0) continue;
				const overlay = document.createElement("div");
				overlay.style.position = "fixed";
				overlay.style.border = `2px solid ${baseColor}`;
				overlay.style.backgroundColor = backgroundColor;
				overlay.style.pointerEvents = "none";
				overlay.style.boxSizing = "border-box";
				const top = rect.top + iframeOffset.y;
				const left = rect.left + iframeOffset.x;
				overlay.style.top = `${top}px`;
				overlay.style.left = `${left}px`;
				overlay.style.width = `${rect.width}px`;
				overlay.style.height = `${rect.height}px`;
				fragment.appendChild(overlay);
				overlays.push({
					element: overlay,
					initialRect: rect
				});
			}
			const firstRect = rects[0];
			label = document.createElement("div");
			label.className = "playwright-highlight-label";
			label.style.position = "fixed";
			label.style.background = baseColor;
			label.style.color = "white";
			label.style.padding = "1px 4px";
			label.style.borderRadius = "4px";
			label.style.fontSize = `${Math.min(12, Math.max(8, firstRect.height / 2))}px`;
			label.textContent = index.toString();
			labelWidth = label.offsetWidth > 0 ? label.offsetWidth : labelWidth;
			labelHeight = label.offsetHeight > 0 ? label.offsetHeight : labelHeight;
			const firstRectTop = firstRect.top + iframeOffset.y;
			const firstRectLeft = firstRect.left + iframeOffset.x;
			let labelTop = firstRectTop + 2;
			let labelLeft = firstRectLeft + firstRect.width - labelWidth - 2;
			if (firstRect.width < labelWidth + 4 || firstRect.height < labelHeight + 4) {
				labelTop = firstRectTop - labelHeight - 2;
				labelLeft = firstRectLeft + firstRect.width - labelWidth;
				if (labelLeft < iframeOffset.x) labelLeft = firstRectLeft;
			}
			labelTop = Math.max(0, Math.min(labelTop, window.innerHeight - labelHeight));
			labelLeft = Math.max(0, Math.min(labelLeft, window.innerWidth - labelWidth));
			label.style.top = `${labelTop}px`;
			label.style.left = `${labelLeft}px`;
			fragment.appendChild(label);
			const updatePositions = () => {
				const newRects = element.getClientRects();
				let newIframeOffset = {
					x: 0,
					y: 0
				};
				if (parentIframe) {
					const iframeRect = parentIframe.getBoundingClientRect();
					newIframeOffset.x = iframeRect.left;
					newIframeOffset.y = iframeRect.top;
				}
				overlays.forEach((overlayData, i) => {
					if (i < newRects.length) {
						const newRect = newRects[i];
						const newTop = newRect.top + newIframeOffset.y;
						const newLeft = newRect.left + newIframeOffset.x;
						overlayData.element.style.top = `${newTop}px`;
						overlayData.element.style.left = `${newLeft}px`;
						overlayData.element.style.width = `${newRect.width}px`;
						overlayData.element.style.height = `${newRect.height}px`;
						overlayData.element.style.display = newRect.width === 0 || newRect.height === 0 ? "none" : "block";
					} else overlayData.element.style.display = "none";
				});
				if (newRects.length < overlays.length) for (let i = newRects.length; i < overlays.length; i++) overlays[i].element.style.display = "none";
				if (label && newRects.length > 0) {
					const firstNewRect = newRects[0];
					const firstNewRectTop = firstNewRect.top + newIframeOffset.y;
					const firstNewRectLeft = firstNewRect.left + newIframeOffset.x;
					let newLabelTop = firstNewRectTop + 2;
					let newLabelLeft = firstNewRectLeft + firstNewRect.width - labelWidth - 2;
					if (firstNewRect.width < labelWidth + 4 || firstNewRect.height < labelHeight + 4) {
						newLabelTop = firstNewRectTop - labelHeight - 2;
						newLabelLeft = firstNewRectLeft + firstNewRect.width - labelWidth;
						if (newLabelLeft < newIframeOffset.x) newLabelLeft = firstNewRectLeft;
					}
					newLabelTop = Math.max(0, Math.min(newLabelTop, window.innerHeight - labelHeight));
					newLabelLeft = Math.max(0, Math.min(newLabelLeft, window.innerWidth - labelWidth));
					label.style.top = `${newLabelTop}px`;
					label.style.left = `${newLabelLeft}px`;
					label.style.display = "block";
				} else if (label) label.style.display = "none";
			};
			const throttleFunction = (func, delay) => {
				let lastCall = 0;
				return (...args) => {
					const now = performance.now();
					if (now - lastCall < delay) return;
					lastCall = now;
					return func(...args);
				};
			};
			const throttledUpdatePositions = throttleFunction(updatePositions, 16);
			window.addEventListener("scroll", throttledUpdatePositions, true);
			window.addEventListener("resize", throttledUpdatePositions);
			cleanupFn = () => {
				window.removeEventListener("scroll", throttledUpdatePositions, true);
				window.removeEventListener("resize", throttledUpdatePositions);
				overlays.forEach((overlay) => overlay.element.remove());
				if (label) label.remove();
			};
			container.appendChild(fragment);
			return index + 1;
		} finally {
			if (cleanupFn) (window._highlightCleanupFunctions = window._highlightCleanupFunctions || []).push(cleanupFn);
		}
	}
	/**
	* @edit scrollable element detection
	* Checks if an element is scrollable. if so, return the scrollable distance on each direction (left right top bottom). if not return null.
	* @note distance smaller than 4 will be considered as not scrollable.
	* @note only check block elements, not inline elements.
	*/
	function isScrollableElement(element) {
		if (!element || element.nodeType !== Node.ELEMENT_NODE) return null;
		const style = getCachedComputedStyle(element);
		if (!style) return null;
		const display = style.display;
		if (display === "inline" || display === "inline-block") return null;
		const overflowX = style.overflowX;
		const overflowY = style.overflowY;
		const hasScrollbarSignal = style.scrollbarWidth && style.scrollbarWidth !== "auto" || style.scrollbarGutter && style.scrollbarGutter !== "auto";
		const scrollableX = overflowX === "auto" || overflowX === "scroll";
		const scrollableY = overflowY === "auto" || overflowY === "scroll";
		if (!scrollableX && !scrollableY && !hasScrollbarSignal) return null;
		const scrollWidth = element.scrollWidth - element.clientWidth;
		const scrollHeight = element.scrollHeight - element.clientHeight;
		const threshold = 4;
		if (scrollWidth < threshold && scrollHeight < threshold) return null;
		if (!scrollableY && !hasScrollbarSignal && scrollWidth < threshold) return null;
		if (!scrollableX && !hasScrollbarSignal && scrollHeight < threshold) return null;
		const distanceToTop = element.scrollTop;
		const distanceToLeft = element.scrollLeft;
		const scrollData = {
			top: distanceToTop,
			right: element.scrollWidth - element.clientWidth - element.scrollLeft,
			bottom: element.scrollHeight - element.clientHeight - element.scrollTop,
			left: distanceToLeft
		};
		addExtraData(element, {
			scrollable: true,
			scrollData
		});
		return scrollData;
	}
	/**
	* Checks if a text node is visible.
	*
	* @param {Text} textNode - The text node to check.
	* @returns {boolean} Whether the text node is visible.
	*/
	function isTextNodeVisible(textNode) {
		try {
			if (viewportExpansion === -1) {
				const parentElement = textNode.parentElement;
				if (!parentElement) return false;
				try {
					return parentElement.checkVisibility({
						checkOpacity: true,
						checkVisibilityCSS: true
					});
				} catch (e) {
					const style = window.getComputedStyle(parentElement);
					return style.display !== "none" && style.visibility !== "hidden" && style.opacity !== "0";
				}
			}
			const range = document.createRange();
			range.selectNodeContents(textNode);
			const rects = range.getClientRects();
			if (!rects || rects.length === 0) return false;
			let isAnyRectVisible = false;
			let isAnyRectInViewport = false;
			for (const rect of rects) if (rect.width > 0 && rect.height > 0) {
				isAnyRectVisible = true;
				if (!(rect.bottom < -viewportExpansion || rect.top > window.innerHeight + viewportExpansion || rect.right < -viewportExpansion || rect.left > window.innerWidth + viewportExpansion)) {
					isAnyRectInViewport = true;
					break;
				}
			}
			if (!isAnyRectVisible || !isAnyRectInViewport) return false;
			const parentElement = textNode.parentElement;
			if (!parentElement) return false;
			try {
				return parentElement.checkVisibility({
					checkOpacity: true,
					checkVisibilityCSS: true
				});
			} catch (e) {
				const style = window.getComputedStyle(parentElement);
				return style.display !== "none" && style.visibility !== "hidden" && style.opacity !== "0";
			}
		} catch (e) {
			console.warn("Error checking text node visibility:", e);
			return false;
		}
	}
	/**
	* Checks if an element is accepted.
	*
	* @param {HTMLElement} element - The element to check.
	* @returns {boolean} Whether the element is accepted.
	*/
	function isElementAccepted(element) {
		if (!element || !element.tagName) return false;
		const alwaysAccept = /* @__PURE__ */ new Set([
			"body",
			"div",
			"main",
			"article",
			"section",
			"nav",
			"header",
			"footer"
		]);
		const tagName = element.tagName.toLowerCase();
		if (alwaysAccept.has(tagName)) return true;
		return !(/* @__PURE__ */ new Set([
			"svg",
			"script",
			"style",
			"link",
			"meta",
			"noscript",
			"template"
		])).has(tagName);
	}
	/**
	* Checks if an element is visible.
	*
	* @param {HTMLElement} element - The element to check.
	* @returns {boolean} Whether the element is visible.
	*/
	function isElementVisible(element) {
		const style = getCachedComputedStyle(element);
		return element.offsetWidth > 0 && element.offsetHeight > 0 && style?.visibility !== "hidden" && style?.display !== "none";
	}
	/**
	* Checks if an element is interactive.
	*
	* lots of comments, and uncommented code - to show the logic of what we already tried
	*
	* One of the things we tried at the beginning was also to use event listeners, and other fancy class, style stuff -> what actually worked best was just combining most things with computed cursor style :)
	*
	* @param {HTMLElement} element - The element to check.
	*/
	function isInteractiveElement(element) {
		if (!element || element.nodeType !== Node.ELEMENT_NODE) return false;
		/**
		* @edit add interactiveBlacklist interactiveWhitelist
		*/
		if (interactiveBlacklist.includes(element)) return false;
		if (interactiveWhitelist.includes(element)) return true;
		const tagName = element.tagName.toLowerCase();
		const style = getCachedComputedStyle(element);
		const interactiveCursors = /* @__PURE__ */ new Set([
			"pointer",
			"move",
			"text",
			"grab",
			"grabbing",
			"cell",
			"copy",
			"alias",
			"all-scroll",
			"col-resize",
			"context-menu",
			"crosshair",
			"e-resize",
			"ew-resize",
			"help",
			"n-resize",
			"ne-resize",
			"nesw-resize",
			"ns-resize",
			"nw-resize",
			"nwse-resize",
			"row-resize",
			"s-resize",
			"se-resize",
			"sw-resize",
			"vertical-text",
			"w-resize",
			"zoom-in",
			"zoom-out"
		]);
		const nonInteractiveCursors = /* @__PURE__ */ new Set([
			"not-allowed",
			"no-drop",
			"wait",
			"progress",
			"initial",
			"inherit"
		]);
		/**
		* Checks if an element has an interactive pointer.
		*
		* @param {HTMLElement} element - The element to check.
		* @returns {boolean} Whether the element has an interactive pointer.
		*/
		function doesElementHaveInteractivePointer(element) {
			if (element.tagName.toLowerCase() === "html") return false;
			if (style?.cursor && interactiveCursors.has(style.cursor)) return true;
			return false;
		}
		if (doesElementHaveInteractivePointer(element)) return true;
		const interactiveElements = /* @__PURE__ */ new Set([
			"a",
			"button",
			"input",
			"select",
			"textarea",
			"details",
			"summary",
			"label",
			"option",
			"optgroup",
			"fieldset",
			"legend"
		]);
		const explicitDisableTags = /* @__PURE__ */ new Set(["disabled", "readonly"]);
		if (interactiveElements.has(tagName)) {
			if (style?.cursor && nonInteractiveCursors.has(style.cursor)) return false;
			for (const disableTag of explicitDisableTags) if (element.hasAttribute(disableTag) || element.getAttribute(disableTag) === "true" || element.getAttribute(disableTag) === "") return false;
			if (element.disabled) return false;
			if (element.readOnly) return false;
			if (element.inert) return false;
			return true;
		}
		const role = element.getAttribute("role");
		const ariaRole = element.getAttribute("aria-role");
		if (element.getAttribute("contenteditable") === "true" || element.isContentEditable) return true;
		if (element.classList && (element.classList.contains("button") || element.classList.contains("dropdown-toggle") || element.getAttribute("data-index") || element.getAttribute("data-toggle") === "dropdown" || element.getAttribute("aria-haspopup") === "true")) return true;
		const interactiveRoles = /* @__PURE__ */ new Set([
			"button",
			"menu",
			"menubar",
			"menuitem",
			"menuitemradio",
			"menuitemcheckbox",
			"radio",
			"checkbox",
			"tab",
			"switch",
			"slider",
			"spinbutton",
			"combobox",
			"searchbox",
			"textbox",
			"listbox",
			"option",
			"scrollbar"
		]);
		if (interactiveElements.has(tagName) || role && interactiveRoles.has(role) || ariaRole && interactiveRoles.has(ariaRole)) return true;
		try {
			if (typeof getEventListeners === "function") {
				const listeners = getEventListeners(element);
				for (const eventType of [
					"click",
					"mousedown",
					"mouseup",
					"dblclick"
				]) if (listeners[eventType] && listeners[eventType].length > 0) return true;
			}
			const getEventListenersForNode = element?.ownerDocument?.defaultView?.getEventListenersForNode || window.getEventListenersForNode;
			if (typeof getEventListenersForNode === "function") {
				const listeners = getEventListenersForNode(element);
				for (const eventType of [
					"click",
					"mousedown",
					"mouseup",
					"keydown",
					"keyup",
					"submit",
					"change",
					"input",
					"focus",
					"blur"
				]) for (const listener of listeners) if (listener.type === eventType) return true;
			}
			for (const attr of [
				"onclick",
				"onmousedown",
				"onmouseup",
				"ondblclick"
			]) if (element.hasAttribute(attr) || typeof element[attr] === "function") return true;
		} catch (e) {}
		/**
		* @edit scrollable element detection
		*/
		if (isScrollableElement(element)) return true;
		return false;
	}
	/**
	* Checks if an element is the topmost element at its position.
	*
	* @param {HTMLElement} element - The element to check.
	* @returns {boolean} Whether the element is the topmost element at its position.
	*/
	function isTopElement(element) {
		if (viewportExpansion === -1) return true;
		const rects = getCachedClientRects(element);
		if (!rects || rects.length === 0) return false;
		let isAnyRectInViewport = false;
		for (const rect of rects) if (rect.width > 0 && rect.height > 0 && !(rect.bottom < -viewportExpansion || rect.top > window.innerHeight + viewportExpansion || rect.right < -viewportExpansion || rect.left > window.innerWidth + viewportExpansion)) {
			isAnyRectInViewport = true;
			break;
		}
		if (!isAnyRectInViewport) return false;
		if (element.ownerDocument !== window.document) return true;
		/**
		* @edit improve `sampleRect`, filter out rects with 0 area
		*/
		let rect = Array.from(rects).find((r) => r.width > 0 && r.height > 0);
		if (!rect) return false;
		const shadowRoot = element.getRootNode();
		if (shadowRoot instanceof ShadowRoot) {
			const centerX = rect.left + rect.width / 2;
			const centerY = rect.top + rect.height / 2;
			try {
				const topEl = shadowRoot.elementFromPoint(centerX, centerY);
				if (!topEl) return false;
				let current = topEl;
				while (current && current !== shadowRoot) {
					if (current === element) return true;
					current = current.parentElement;
				}
				return false;
			} catch (e) {
				return true;
			}
		}
		const margin = 5;
		return [
			{
				x: rect.left + rect.width / 2,
				y: rect.top + rect.height / 2
			},
			{
				x: rect.left + margin,
				y: rect.top + margin
			},
			{
				x: rect.right - margin,
				y: rect.bottom - margin
			}
		].some(({ x, y }) => {
			try {
				const topEl = document.elementFromPoint(x, y);
				if (!topEl) return false;
				let current = topEl;
				while (current && current !== document.documentElement) {
					if (current === element) return true;
					current = current.parentElement;
				}
				return false;
			} catch (e) {
				return true;
			}
		});
	}
	/**
	* Checks if an element is within the expanded viewport.
	*
	* @param {HTMLElement} element - The element to check.
	* @param {number} viewportExpansion - The viewport expansion.
	* @returns {boolean} Whether the element is within the expanded viewport.
	*/
	function isInExpandedViewport(element, viewportExpansion) {
		if (viewportExpansion === -1) return true;
		const rects = element.getClientRects();
		if (!rects || rects.length === 0) {
			const boundingRect = getCachedBoundingRect(element);
			if (!boundingRect || boundingRect.width === 0 || boundingRect.height === 0) return false;
			return !(boundingRect.bottom < -viewportExpansion || boundingRect.top > window.innerHeight + viewportExpansion || boundingRect.right < -viewportExpansion || boundingRect.left > window.innerWidth + viewportExpansion);
		}
		for (const rect of rects) {
			if (rect.width === 0 || rect.height === 0) continue;
			if (!(rect.bottom < -viewportExpansion || rect.top > window.innerHeight + viewportExpansion || rect.right < -viewportExpansion || rect.left > window.innerWidth + viewportExpansion)) return true;
		}
		return false;
	}
	/**
	* Checks if an element is an interactive candidate.
	*
	* @param {HTMLElement} element - The element to check.
	* @returns {boolean} Whether the element is an interactive candidate.
	*/
	const INTERACTIVE_ARIA_ATTRS = [
		"aria-expanded",
		"aria-checked",
		"aria-selected",
		"aria-pressed",
		"aria-haspopup",
		"aria-controls",
		"aria-owns",
		"aria-activedescendant",
		"aria-valuenow",
		"aria-valuetext",
		"aria-valuemax",
		"aria-valuemin",
		"aria-autocomplete"
	];
	function hasInteractiveAria(el) {
		for (let i = 0; i < INTERACTIVE_ARIA_ATTRS.length; i++) if (el.hasAttribute(INTERACTIVE_ARIA_ATTRS[i])) return true;
		return false;
	}
	function isInteractiveCandidate(element) {
		if (!element || element.nodeType !== Node.ELEMENT_NODE) return false;
		const tagName = element.tagName.toLowerCase();
		if ((/* @__PURE__ */ new Set([
			"a",
			"button",
			"input",
			"select",
			"textarea",
			"details",
			"summary",
			"label"
		])).has(tagName)) return true;
		return element.hasAttribute("onclick") || element.hasAttribute("role") || element.hasAttribute("tabindex") || hasInteractiveAria(element) || element.hasAttribute("data-action") || element.getAttribute("contenteditable") === "true";
	}
	const DISTINCT_INTERACTIVE_TAGS = /* @__PURE__ */ new Set([
		"a",
		"button",
		"input",
		"select",
		"textarea",
		"summary",
		"details",
		"label",
		"option",
		"li"
	]);
	const DISTINCT_INTERACTIVE_ROLES = /* @__PURE__ */ new Set([
		"button",
		"link",
		"menuitem",
		"menuitemradio",
		"menuitemcheckbox",
		"radio",
		"checkbox",
		"tab",
		"switch",
		"slider",
		"spinbutton",
		"combobox",
		"searchbox",
		"textbox",
		"listbox",
		"listitem",
		"treeitem",
		"row",
		"option",
		"scrollbar"
	]);
	/**
	* Heuristically determines if an element should be considered as independently interactive,
	* even if it's nested inside another interactive container.
	*
	* This function helps detect deeply nested actionable elements (e.g., menu items within a button)
	* that may not be picked up by strict interactivity checks.
	*
	* @param {HTMLElement} element - The element to check.
	* @returns {boolean} Whether the element is heuristically interactive.
	*/
	function isHeuristicallyInteractive(element) {
		if (!element || element.nodeType !== Node.ELEMENT_NODE) return false;
		if (!isElementVisible(element)) return false;
		const hasInteractiveAttributes = element.hasAttribute("role") || element.hasAttribute("tabindex") || element.hasAttribute("onclick") || typeof element.onclick === "function";
		const hasInteractiveClass = /\b(btn|clickable|menu|item|entry|link)\b/i.test(element.className || "");
		const isInKnownContainer = Boolean(element.closest("button,a,[role=\"button\"],.menu,.dropdown,.list,.toolbar"));
		const hasVisibleChildren = [...element.children].some(isElementVisible);
		const isParentBody = element.parentElement && element.parentElement.isSameNode(document.body);
		return (isInteractiveElement(element) || hasInteractiveAttributes || hasInteractiveClass) && hasVisibleChildren && isInKnownContainer && !isParentBody;
	}
	/**
	* Checks if an element likely represents a distinct interaction
	* separate from its parent (if the parent is also interactive).
	*
	* @param {HTMLElement} element - The element to check.
	* @returns {boolean} Whether the element is a distinct interaction.
	*/
	function isElementDistinctInteraction(element) {
		if (!element || element.nodeType !== Node.ELEMENT_NODE) return false;
		const tagName = element.tagName.toLowerCase();
		const role = element.getAttribute("role");
		if (tagName === "iframe") return true;
		if (DISTINCT_INTERACTIVE_TAGS.has(tagName)) return true;
		if (role && DISTINCT_INTERACTIVE_ROLES.has(role)) return true;
		if (element.isContentEditable || element.getAttribute("contenteditable") === "true") return true;
		if (element.hasAttribute("data-testid") || element.hasAttribute("data-cy") || element.hasAttribute("data-test")) return true;
		if (element.hasAttribute("onclick") || typeof element.onclick === "function") return true;
		if (hasInteractiveAria(element)) return true;
		try {
			const getEventListenersForNode = element?.ownerDocument?.defaultView?.getEventListenersForNode || window.getEventListenersForNode;
			if (typeof getEventListenersForNode === "function") {
				const listeners = getEventListenersForNode(element);
				for (const eventType of [
					"click",
					"mousedown",
					"mouseup",
					"keydown",
					"keyup",
					"submit",
					"change",
					"input",
					"focus",
					"blur"
				]) for (const listener of listeners) if (listener.type === eventType) return true;
			}
			if ([
				"onmousedown",
				"onmouseup",
				"onkeydown",
				"onkeyup",
				"onsubmit",
				"onchange",
				"oninput",
				"onfocus",
				"onblur"
			].some((attr) => element.hasAttribute(attr))) return true;
		} catch (e) {}
		if (isHeuristicallyInteractive(element)) return true;
		if (extraData.get(element)?.scrollable) return true;
		return false;
	}
	/**
	* Handles the logic for deciding whether to highlight an element and performing the highlight.
	* @param {
	{
	tagName: string;
	attributes: Record<string, string>;
	xpath: any;
	children: never[];
	isVisible?: boolean;
	isTopElement?: boolean;
	isInteractive?: boolean;
	isInViewport?: boolean;
	highlightIndex?: number;
	shadowRoot?: boolean;
	}} nodeData - The node data object.
	* @param {HTMLElement} node - The node to highlight.
	* @param {HTMLElement | null} parentIframe - The parent iframe node.
	* @param {boolean} isParentHighlighted - Whether the parent node is highlighted.
	* @returns {boolean} Whether the element was highlighted.
	*/
	function handleHighlighting(nodeData, node, parentIframe, isParentHighlighted) {
		if (!nodeData.isInteractive) return false;
		let shouldHighlight = false;
		if (!isParentHighlighted) shouldHighlight = true;
		else if (isElementDistinctInteraction(node)) shouldHighlight = true;
		else shouldHighlight = false;
		if (shouldHighlight) {
			nodeData.isInViewport = isInExpandedViewport(node, viewportExpansion);
			if (nodeData.isInViewport || viewportExpansion === -1) {
				nodeData.highlightIndex = highlightIndex++;
				if (doHighlightElements) {
					if (focusHighlightIndex >= 0) {
						if (focusHighlightIndex === nodeData.highlightIndex) highlightElement(node, nodeData.highlightIndex, parentIframe);
					} else highlightElement(node, nodeData.highlightIndex, parentIframe);
					return true;
				}
			}
		}
		return false;
	}
	/**
	* Creates a node data object for a given node and its descendants.
	*
	* @param {HTMLElement} node - The node to process.
	* @param {HTMLElement | null} parentIframe - The parent iframe node.
	* @param {boolean} isParentHighlighted - Whether the parent node is highlighted.
	* @returns {string | null} The ID of the node data object, or null if the node is not processed.
	*/
	function buildDomTree(node, parentIframe = null, isParentHighlighted = false, depth = 0) {
		if (++inspectedNodes > nodeLimit || depth > 32) return null;
		if (node?.nodeType === Node.ELEMENT_NODE && node.matches(
			"iframe, frame, object, embed, script, style, template, noscript, [hidden], [inert], [contenteditable]"
		)) return null;
		if (node?.nodeType === Node.TEXT_NODE && node.parentElement?.closest("input, textarea, select")) return null;
		if (!node || node.id === HIGHLIGHT_CONTAINER_ID || node.nodeType !== Node.ELEMENT_NODE && node.nodeType !== Node.TEXT_NODE) return null;
		if (!node || node.id === HIGHLIGHT_CONTAINER_ID) return null;
		/**
		* @edit add `data-browser-use-ignore` attribute
		*/
		if (node.dataset?.browserUseIgnore === "true" || node.dataset?.pageAgentIgnore === "true") return null;
		/**
		* @edit exclude aria-hidden elements
		*/
		if (node.getAttribute && node.getAttribute("aria-hidden") === "true") return null;
		if (node === document.body) {
			const nodeData = {
				tagName: "body",
				attributes: {},
				xpath: "/body",
				children: []
			};
			for (const child of node.childNodes) {
				if (inspectedNodes >= nodeLimit) break;
				const domElement = buildDomTree(child, parentIframe, false, depth + 1);
				if (domElement) nodeData.children.push(domElement);
			}
			const id = `${ID.current++}`;
			DOM_HASH_MAP[id] = nodeData;
			return id;
		}
		if (node.nodeType !== Node.ELEMENT_NODE && node.nodeType !== Node.TEXT_NODE) return null;
		if (node.nodeType === Node.TEXT_NODE) {
			const textContent = node.textContent?.slice(0, 384).trim();
			if (!textContent) return null;
			const parentElement = node.parentElement;
			if (!parentElement || parentElement.tagName.toLowerCase() === "script") return null;
			const id = `${ID.current++}`;
			DOM_HASH_MAP[id] = {
				type: "TEXT_NODE",
				text: textContent,
				isVisible: isTextNodeVisible(node)
			};
			return id;
		}
		if (node.nodeType === Node.ELEMENT_NODE && !isElementAccepted(node)) return null;
		if (viewportExpansion !== -1 && !node.shadowRoot) {
			const rect = getCachedBoundingRect(node);
			const style = getCachedComputedStyle(node);
			const isFixedOrSticky = style && (style.position === "fixed" || style.position === "sticky");
			const hasSize = node.offsetWidth > 0 || node.offsetHeight > 0;
			if (!rect || !isFixedOrSticky && !hasSize && (rect.bottom < -viewportExpansion || rect.top > window.innerHeight + viewportExpansion || rect.right < -viewportExpansion || rect.left > window.innerWidth + viewportExpansion)) return null;
		}
		/**
		* @type {
		{
		tagName: string;
		attributes: Record<string, string | null>;
		xpath: any;
		children: never[];
		isVisible?: boolean;
		isTopElement?: boolean;
		isInteractive?: boolean;
		isInViewport?: boolean;
		highlightIndex?: number;
		shadowRoot?: boolean;
		}
		} nodeData - The node data object.
		*/
		const nodeData = {
			tagName: node.tagName.toLowerCase(),
			attributes: {},
			/**
			* @edit no need for xpath
			*/
			children: []
		};
		let nodeWasHighlighted = false;
		if (node.nodeType === Node.ELEMENT_NODE) {
			nodeData.isVisible = isElementVisible(node);
			if (nodeData.isVisible) {
				nodeData.isTopElement = isTopElement(node);
				const role = node.getAttribute("role");
				const isMenuContainer = role === "menu" || role === "menubar" || role === "listbox";
				if (nodeData.isTopElement || isMenuContainer) {
					nodeData.isInteractive = approvedControls.has(node);
					if (nodeData.isInteractive) nodeData.attributes = Object.fromEntries(
						["id", "type", "aria-label"].map(name => [name, (node.getAttribute(name) || "").slice(0, 160)])
					);
					nodeWasHighlighted = handleHighlighting(nodeData, node, parentIframe, isParentHighlighted);
					/**
					* @edit direct dom ref
					*/
					nodeData.ref = node;
				}
			}
		}
		for (const child of node.childNodes) {
			if (inspectedNodes >= nodeLimit) break;
			const domElement = buildDomTree(child, parentIframe, nodeWasHighlighted || isParentHighlighted, depth + 1);
			if (domElement) nodeData.children.push(domElement);
		}
		if (nodeData.tagName === "a" && nodeData.children.length === 0 && !nodeData.attributes.href) {
			const rect = getCachedBoundingRect(node);
			if (!(rect && rect.width > 0 && rect.height > 0 || node.offsetWidth > 0 || node.offsetHeight > 0)) return null;
		}
		/**
		* @edit add `extra` field for extra data
		*/
		nodeData.extra = extraData.get(node) || null;
		const id = `${ID.current++}`;
		DOM_HASH_MAP[id] = nodeData;
		return id;
	}
	const rootId = buildDomTree(document.body);
	DOM_CACHE.clearCache();
	return {
		rootId,
		map: DOM_HASH_MAP
	};
};
//#endregion
//#region src/dom/index.ts
var dom_exports = /* @__PURE__ */ __exportAll({
	cleanUpHighlights: () => cleanUpHighlights,
	flatTreeToString: () => flatTreeToString,
	getAllTextTillNextClickableElement: () => getAllTextTillNextClickableElement,
	getElementTextMap: () => getElementTextMap,
	getFlatTree: () => getFlatTree,
	getSelectorMap: () => getSelectorMap,
	resolveViewportExpansion: () => resolveViewportExpansion
});
/**
* Viewport expansion for DOM tree extraction.
* -1 means full page (no viewport restriction)
* 0 means viewport only
* positive values expand the viewport by that many pixels
*
* @note Since isTopElement depends on elementFromPoint,
* it returns null when out of viewport, this feature has no practical use, only differ between -1 and 0
*/
var DEFAULT_VIEWPORT_EXPANSION = -1;
function resolveViewportExpansion(viewportExpansion) {
	return viewportExpansion ?? DEFAULT_VIEWPORT_EXPANSION;
}
var SEMANTIC_TAGS = /* @__PURE__ */ new Set([
	"main", "section", "h1", "h2", "h3",
	"nav",
	"menu",
	"header",
	"footer",
	"aside",
	"dialog"
]);
/**
* 用于检测可交互元素是否是新出现的。
*/
var newElementsCache = /* @__PURE__ */ new WeakMap();
function getFlatTree(config) {
	const viewportExpansion = resolveViewportExpansion(config.viewportExpansion);
	const interactiveBlacklist = [];
	for (const item of config.interactiveBlacklist || []) if (typeof item === "function") interactiveBlacklist.push(item());
	else interactiveBlacklist.push(item);
	const interactiveWhitelist = [];
	for (const item of config.interactiveWhitelist || []) if (typeof item === "function") interactiveWhitelist.push(item());
	else interactiveWhitelist.push(item);
	const elements = dom_tree_default({
		doHighlightElements: false,
		debugMode: false,
		focusHighlightIndex: -1,
		viewportExpansion,
		interactiveBlacklist,
		interactiveWhitelist,
		highlightOpacity: config.highlightOpacity ?? 0,
		highlightLabelOpacity: config.highlightLabelOpacity ?? .1
	});
	const currentUrl = window.location.href;
	/**
	* 标记新出现的元素
	* @todo browser-use 使用 hash(位置，属性等信息) 来判断是否同一个元素，
	*       能够解决 1. 元素被删除后重新添加 2. 页面卸载 等问题。
	*       这里先简单做.
	*/
	for (const nodeId in elements.map) {
		const node = elements.map[nodeId];
		if (node.isInteractive && node.ref) {
			const ref = node.ref;
			if (!newElementsCache.has(ref)) {
				newElementsCache.set(ref, currentUrl);
				node.isNew = true;
			}
		}
	}
	return elements;
}
var globRegexCache = /* @__PURE__ */ new Map();
function globToRegex(pattern) {
	let regex = globRegexCache.get(pattern);
	if (!regex) {
		const escaped = pattern.replace(/[.+^${}()|[\]\\]/g, "\\$&");
		regex = new RegExp(`^${escaped.replace(/\*/g, ".*")}$`);
		globRegexCache.set(pattern, regex);
	}
	return regex;
}
function matchAttributes(attrs, patterns) {
	const result = {};
	for (const pattern of patterns) if (pattern.includes("*")) {
		const regex = globToRegex(pattern);
		for (const key of Object.keys(attrs)) if (regex.test(key) && attrs[key].trim()) result[key] = attrs[key].trim();
	} else {
		const value = attrs[pattern];
		if (value && value.trim()) result[pattern] = value.trim();
	}
	return result;
}
/**
* 对应 python 中的 views::clickable_elements_to_string,
* 将 dom 信息处理成适合 llm 阅读的文本格式
* @形如
* ``` text
* [0]<a aria-label=page-agent.js 首页 />
* [1]<div >P />
* [2]<div >page-agent.js
* UI Agent in your webpage />
* [3]<a >文档 />
* [4]<a aria-label=查看源码（在新窗口打开）>源码 />
* UI Agent in your webpage
* 用户输入需求，AI 理解页面并自动操作。
* [5]<a role=button>快速开始 />
* [6]<a role=button>查看文档 />
* 无需后端
* ```
* 其中可交互元素用序号标出，提示llm可以用序号操作。
* 缩进代表父子关系。
* 普通文本则直接列出来。
*
* @todo 数据脱敏过滤器
*/
function flatTreeToString(flatTree, includeAttributes = [], keepSemanticTags = false) {
	const DEFAULT_INCLUDE_ATTRIBUTES = [
		"title",
		"type",
		"checked",
		"name",
		"role",
		"value",
		"placeholder",
		"data-date-format",
		"alt",
		"aria-label",
		"aria-expanded",
		"data-state",
		"aria-checked",
		"id",
		"for",
		"target",
		"aria-haspopup",
		"aria-controls",
		"aria-owns",
		"contenteditable"
	];
	const includeAttrs = [...includeAttributes, ...DEFAULT_INCLUDE_ATTRIBUTES];
	const capTextLength = (text, maxLength) => {
		if (text.length > maxLength) return text.substring(0, maxLength) + "...";
		return text;
	};
	const buildTreeNode = (nodeId) => {
		const node = flatTree.map[nodeId];
		if (!node) return null;
		if (node.type === "TEXT_NODE") {
			const textNode = node;
			return {
				type: "text",
				text: textNode.text,
				isVisible: textNode.isVisible,
				parent: null,
				children: []
			};
		} else {
			const elementNode = node;
			const children = [];
			if (elementNode.children) for (const childId of elementNode.children) {
				const child = buildTreeNode(childId);
				if (child) {
					child.parent = null;
					children.push(child);
				}
			}
			return {
				type: "element",
				tagName: elementNode.tagName,
				attributes: elementNode.attributes ?? {},
				isVisible: elementNode.isVisible ?? false,
				isInteractive: elementNode.isInteractive ?? false,
				isTopElement: elementNode.isTopElement ?? false,
				isNew: elementNode.isNew ?? false,
				highlightIndex: elementNode.highlightIndex,
				parent: null,
				children,
				extra: elementNode.extra ?? {}
			};
		}
	};
	const setParentReferences = (node, parent = null) => {
		node.parent = parent;
		for (const child of node.children) setParentReferences(child, node);
	};
	const rootNode = buildTreeNode(flatTree.rootId);
	if (!rootNode) return "";
	setParentReferences(rootNode);
	const hasParentWithHighlightIndex = (node) => {
		let current = node.parent;
		while (current) {
			if (current.type === "element" && current.highlightIndex !== void 0) return true;
			current = current.parent;
		}
		return false;
	};
	const processNode = (node, depth, result) => {
		let nextDepth = depth;
		const depthStr = "	".repeat(depth);
		if (node.type === "element") {
			const isSemantic = keepSemanticTags && node.tagName && SEMANTIC_TAGS.has(node.tagName);
			if (node.highlightIndex !== void 0) {
				nextDepth += 1;
				const text = getAllTextTillNextClickableElement(node);
				let attributesHtmlStr = "";
				if (includeAttrs.length > 0 && node.attributes) {
					const attributesToInclude = matchAttributes(node.attributes, includeAttrs);
					const keys = Object.keys(attributesToInclude);
					if (keys.length > 1) {
						const keysToRemove = /* @__PURE__ */ new Set();
						const seenValues = {};
						for (const key of keys) {
							const value = attributesToInclude[key];
							if (value.length > 5) {
								if (value in seenValues) keysToRemove.add(key);
								else seenValues[value] = key;
							}
						}
						for (const key of keysToRemove) delete attributesToInclude[key];
					}
					if (attributesToInclude.role === node.tagName) delete attributesToInclude.role;
					for (const attr of [
						"aria-label",
						"placeholder",
						"title"
					]) if (attributesToInclude[attr] && attributesToInclude[attr].toLowerCase().trim() === text.toLowerCase().trim()) delete attributesToInclude[attr];
					if (Object.keys(attributesToInclude).length > 0) attributesHtmlStr = Object.entries(attributesToInclude).map(([key, value]) => `${key}=${capTextLength(value, 20)}`).join(" ");
				}
				let line = `${depthStr}${node.isNew ? `*[${node.highlightIndex}]` : `[${node.highlightIndex}]`}<${node.tagName ?? ""}`;
				if (attributesHtmlStr) line += ` ${attributesHtmlStr}`;
				/**
				* @edit scrollable 数据
				*/
				if (node.extra) {
					if (node.extra.scrollable) {
						let scrollDataText = "";
						if (node.extra.scrollData?.left) scrollDataText += `left=${node.extra.scrollData.left}, `;
						if (node.extra.scrollData?.top) scrollDataText += `top=${node.extra.scrollData.top}, `;
						if (node.extra.scrollData?.right) scrollDataText += `right=${node.extra.scrollData.right}, `;
						if (node.extra.scrollData?.bottom) scrollDataText += `bottom=${node.extra.scrollData.bottom}`;
						line += ` data-scrollable="${scrollDataText}"`;
					}
				}
				if (text) {
					const trimmedText = text.trim();
					if (!attributesHtmlStr) line += " ";
					line += `>${trimmedText}`;
				} else if (!attributesHtmlStr) line += " ";
				line += " />";
				result.push(line);
			}
			const emitSemantic = isSemantic && node.highlightIndex === void 0;
			const mark = emitSemantic ? result.length : -1;
			if (emitSemantic) {
				result.push(`${depthStr}<${node.tagName}>`);
				nextDepth += 1;
			}
			for (const child of node.children) processNode(child, nextDepth, result);
			if (emitSemantic) {
				if (result.length === mark + 1) result.pop();
				else result.push(`${depthStr}</${node.tagName}>`);
			}
		} else if (node.type === "text") {
			if (hasParentWithHighlightIndex(node)) return;
			if (node.parent && node.parent.type === "element" && node.parent.isVisible && node.parent.isTopElement) result.push(`${depthStr}${node.text ?? ""}`);
		}
	};
	const result = [];
	processNode(rootNode, 0, result);
	return result.join("\n");
}
var getAllTextTillNextClickableElement = (node, maxDepth = -1) => {
	const textParts = [];
	const collectText = (currentNode, currentDepth) => {
		if (maxDepth !== -1 && currentDepth > maxDepth) return;
		if (currentNode.type === "element" && currentNode !== node && currentNode.highlightIndex !== void 0) return;
		if (currentNode.type === "text" && currentNode.text) textParts.push(currentNode.text);
		else if (currentNode.type === "element") for (const child of currentNode.children) collectText(child, currentDepth + 1);
	};
	collectText(node, 0);
	return textParts.join("\n").trim();
};
function getSelectorMap(flatTree) {
	const selectorMap = /* @__PURE__ */ new Map();
	const keys = Object.keys(flatTree.map);
	for (const key of keys) {
		const node = flatTree.map[key];
		if (node.isInteractive && typeof node.highlightIndex === "number") selectorMap.set(node.highlightIndex, node);
	}
	return selectorMap;
}
function getElementTextMap(simplifiedHTML) {
	const lines = simplifiedHTML.split("\n").map((line) => line.trim()).filter((line) => line.length > 0);
	const elementTextMap = /* @__PURE__ */ new Map();
	for (const line of lines) {
		const match = /^\[(\d+)\]<[^>]+>([^<]*)/.exec(line);
		if (match) {
			const index = parseInt(match[1], 10);
			elementTextMap.set(index, line);
		}
	}
	return elementTextMap;
}
function cleanUpHighlights() {
	const cleanupFunctions = window._highlightCleanupFunctions || [];
	for (const cleanup of cleanupFunctions) if (typeof cleanup === "function") cleanup();
	window._highlightCleanupFunctions = [];
}
//#endregion
//#region src/dom/getPageInfo.ts
function getPageInfo() {
	const viewport_width = window.innerWidth;
	const viewport_height = window.innerHeight;
	const page_width = Math.max(document.documentElement.scrollWidth, document.body.scrollWidth || 0);
	const page_height = Math.max(document.documentElement.scrollHeight, document.body.scrollHeight || 0);
	const scroll_x = window.scrollX || window.pageXOffset || document.documentElement.scrollLeft || 0;
	const scroll_y = window.scrollY || window.pageYOffset || document.documentElement.scrollTop || 0;
	const pixels_below = Math.max(0, page_height - (window.innerHeight + scroll_y));
	const pixels_right = Math.max(0, page_width - (window.innerWidth + scroll_x));
	return {
		viewport_width,
		viewport_height,
		page_width,
		page_height,
		scroll_x,
		scroll_y,
		pixels_above: scroll_y,
		pixels_below,
		pages_above: viewport_height > 0 ? scroll_y / viewport_height : 0,
		pages_below: viewport_height > 0 ? pixels_below / viewport_height : 0,
		total_pages: viewport_height > 0 ? page_height / viewport_height : 0,
		current_page_position: scroll_y / Math.max(1, page_height - viewport_height),
		pixels_left: scroll_x,
		pixels_right
	};
}
//#endregion
//#region src/patches/react.ts
function patchReact(pageController) {
	const reactRootElements = document.querySelectorAll("[data-reactroot], [data-reactid], [data-react-checksum], #root, #app, [id^=\"root-\"], [id^=\"app-\"], #adex-wrapper, #adex-root");
	for (const element of reactRootElements) element.setAttribute("data-page-agent-not-interactive", "true");
}
/**
* @todo (Heavy, might have false negatives) Interaction detection, if element width/height equals body offsetWidth/Height, consider it root element and non-interactive (React often attaches many events to root elements, causing false positives)
*/
//#endregion
//#region src/PageController.ts
/**
* Copyright (C) 2025 Alibaba Group Holding Limited
* All rights reserved.
*
* PageController - Manages DOM operations and element interactions.
* Designed to be independent of LLM and can be tested in unit tests.
* All public methods are async for potential remote calling support.
*/
/**
* PageController manages DOM state and element interactions.
* It provides async methods for all DOM operations, keeping state isolated.
*
* @lifecycle
* - beforeUpdate: Emitted before the DOM tree is updated.
* - afterUpdate: Emitted after the DOM tree is updated.
*/
var PageController = class extends EventTarget {
	config;
	/** Corresponds to eval_page in browser-use */
	flatTree = null;
	/**
	* All highlighted index-mapped interactive elements
	* Corresponds to DOMState.selector_map in browser-use
	*/
	selectorMap = /* @__PURE__ */ new Map();
	/** Index -> element text description mapping */
	elementTextMap = /* @__PURE__ */ new Map();
	/**
	* Simplified HTML for LLM consumption.
	* Corresponds to clickable_elements_to_string in browser-use
	*/
	simplifiedHTML = "<EMPTY>";
	/** last time the tree was updated */
	lastTimeUpdate = 0;
	/** Whether the tree has been indexed at least once */
	isIndexed = false;
	/** Visual mask overlay for blocking user interaction during automation */
	mask = null;
	maskReady = null;
	constructor(config = {}) {
		super();
		this.config = config;
	}
	/**
	* Get current page URL
	*/
	async getCurrentUrl() {
		return window.location.href;
	}
	/**
	* Get last tree update timestamp
	*/
	async getLastUpdateTime() {
		return this.lastTimeUpdate;
	}
	/**
	* Get structured browser state for LLM consumption.
	* Automatically calls updateTree() to refresh the DOM state.
	*/
	async getBrowserState() {
		const url = window.location.href;
		const title = document.title;
		const pi = getPageInfo();
		const viewportExpansion = resolveViewportExpansion(this.config.viewportExpansion);
		await this.updateTree();
		const content = this.simplifiedHTML;
		return {
			url,
			title,
			header: `${`Current Page: [${title}](${url})`}\n${`Page info: ${pi.viewport_width}x${pi.viewport_height}px viewport, ${pi.page_width}x${pi.page_height}px total page size, ${pi.pages_above.toFixed(1)} pages above, ${pi.pages_below.toFixed(1)} pages below, ${pi.total_pages.toFixed(1)} total pages, at ${(pi.current_page_position * 100).toFixed(0)}% of page`}\n\n${viewportExpansion === -1 ? "Interactive elements from top layer of the current page (full page):" : "Interactive elements from top layer of the current page inside the viewport:"}\n\n${pi.pixels_above > 4 && viewportExpansion !== -1 ? `... ${pi.pixels_above} pixels above (${pi.pages_above.toFixed(1)} pages) - scroll to see more ...` : "[Start of page]"}`,
			content,
			footer: pi.pixels_below > 4 && viewportExpansion !== -1 ? `... ${pi.pixels_below} pixels below (${pi.pages_below.toFixed(1)} pages) - scroll to see more ...` : "[End of page]"
		};
	}
	/**
	* Update DOM tree, returns simplified HTML for LLM.
	* This is the main method to refresh the page state.
	* Automatically bypasses mask during DOM extraction if enabled.
	*/
	async updateTree() {
		this.dispatchEvent(new Event("beforeUpdate"));
		this.lastTimeUpdate = Date.now();
		if (this.mask) this.mask.wrapper.style.pointerEvents = "none";
		cleanUpHighlights();
		const blacklist = [...this.config.interactiveBlacklist || [], ...Array.from(document.querySelectorAll("[data-page-agent-not-interactive]"))];
		this.flatTree = getFlatTree({
			...this.config,
			interactiveBlacklist: blacklist
		});
		this.simplifiedHTML = flatTreeToString(this.flatTree, this.config.includeAttributes, this.config.keepSemanticTags);
		this.selectorMap.clear();
		this.selectorMap = getSelectorMap(this.flatTree);
		this.elementTextMap.clear();
		this.elementTextMap = getElementTextMap(this.simplifiedHTML);
		this.isIndexed = true;
		if (this.mask) this.mask.wrapper.style.pointerEvents = "auto";
		this.dispatchEvent(new Event("afterUpdate"));
		return this.simplifiedHTML;
	}
	/**
	* Clean up all element highlights
	*/
	async cleanUpHighlights() {
		console.log("[PageController] cleanUpHighlights");
		cleanUpHighlights();
	}
	/**
	* Ensure the tree has been indexed before any index-based operation.
	* Throws if updateTree() hasn't been called yet.
	*/
	assertIndexed() {
		if (!this.isIndexed) throw new Error("DOM tree not indexed yet. Can not perform actions on elements.");
	}
	/**
	* Click element by index
	*/
	async clickElement(index) {
		try {
			this.assertIndexed();
			const element = getElementByIndex(this.selectorMap, index);
			const elemText = this.elementTextMap.get(index);
			await clickElement(element);
			if (isAnchorElement(element) && element.target === "_blank") return {
				success: true,
				message: `✅ Clicked element (${elemText ?? index}). ⚠️ Link opened in a new tab.`
			};
			return {
				success: true,
				message: `✅ Clicked element (${elemText ?? index}).`
			};
		} catch (error) {
			return {
				success: false,
				message: `❌ Failed to click element: ${error}`
			};
		}
	}
	/**
	* Input text into element by index
	*/
	async inputText(index, text) {
		try {
			this.assertIndexed();
			const element = getElementByIndex(this.selectorMap, index);
			const elemText = this.elementTextMap.get(index);
			await inputTextElement(element, text);
			return {
				success: true,
				message: `✅ Input text (${text}) into element (${elemText ?? index}).`
			};
		} catch (error) {
			return {
				success: false,
				message: `❌ Failed to input text: ${error}`
			};
		}
	}
	/**
	* Select dropdown option by index and option text
	*/
	async selectOption(index, optionText) {
		try {
			this.assertIndexed();
			const element = getElementByIndex(this.selectorMap, index);
			const elemText = this.elementTextMap.get(index);
			await selectOptionElement(element, optionText);
			return {
				success: true,
				message: `✅ Selected option (${optionText}) in element (${elemText ?? index}).`
			};
		} catch (error) {
			return {
				success: false,
				message: `❌ Failed to select option: ${error}`
			};
		}
	}
	/**
	* Scroll vertically
	*/
	async scroll(options) {
		try {
			const { down, numPages, pixels, index } = options;
			this.assertIndexed();
			return {
				success: true,
				message: await scrollVertically((pixels ?? numPages * window.innerHeight) * (down ? 1 : -1), index !== void 0 ? getElementByIndex(this.selectorMap, index) : null)
			};
		} catch (error) {
			return {
				success: false,
				message: `❌ Failed to scroll: ${error}`
			};
		}
	}
	/**
	* Scroll horizontally
	*/
	async scrollHorizontally(options) {
		try {
			const { right, pixels, index } = options;
			this.assertIndexed();
			return {
				success: true,
				message: await scrollHorizontally(pixels * (right ? 1 : -1), index !== void 0 ? getElementByIndex(this.selectorMap, index) : null)
			};
		} catch (error) {
			return {
				success: false,
				message: `❌ Failed to scroll horizontally: ${error}`
			};
		}
	}
	/**
	* Show the visual mask overlay.
	* Only works after mask is setup.
	*/
	async showMask() {
		await this.maskReady;
		this.mask?.show();
	}
	/**
	* Hide the visual mask overlay.
	* Only works after mask is setup.
	*/
	async hideMask() {
		await this.maskReady;
		this.mask?.hide();
	}
	/**
	* Dispose and clean up resources
	*/
	dispose() {
		cleanUpHighlights();
		this.flatTree = null;
		this.selectorMap.clear();
		this.elementTextMap.clear();
		this.simplifiedHTML = "<EMPTY>";
		this.isIndexed = false;
		this.mask?.dispose();
		this.mask = null;
	}
};
//#endregion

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

})();
