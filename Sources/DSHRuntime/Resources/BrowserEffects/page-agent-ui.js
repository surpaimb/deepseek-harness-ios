(() => {
(function() {	try {		if (typeof document != "undefined") {			var elementStyle = document.createElement("style");			elementStyle.appendChild(document.createTextNode("._wrapper_1tu05_1 {\n	position: fixed;\n	bottom: 100px;\n	left: 50%;\n	transform: translateX(-50%) translateY(20px);\n	opacity: 0;\n	z-index: 2147483642; /* 比 SimulatorMask 高一层 */\n	box-sizing: border-box;\n\n	overflow: visible;\n\n	* {\n		box-sizing: border-box;\n	}\n\n	--width: 360px;\n	--height: 40px;\n	--border-radius: 12px;\n\n	--side-space: 12px; /* 控制栏两侧的间距 */\n	--history-width: calc(var(--width) - var(--side-space) * 2);\n\n	--color-1: rgb(57, 182, 255);\n	--color-2: rgb(189, 69, 251);\n	--color-3: rgb(255, 87, 51);\n	--color-4: rgb(255, 214, 0);\n\n	width: var(--width);\n	height: var(--height);\n\n	transition: all 0.3s ease-in-out;\n\n	/* 响应式设计 */\n	@media (max-width: 480px) {\n		width: calc(100vw - 40px);\n		--width: calc(100vw - 40px);\n	}\n\n	._background_1tu05_39 {\n		position: absolute;\n		inset: -2px -8px;\n		border-radius: calc(var(--border-radius) + 4px);\n		filter: blur(16px);\n		overflow: hidden;\n		/* mix-blend-mode: lighten; */\n		/* display: none; */\n\n		&::before {\n			content: '';\n			z-index: -1;\n			pointer-events: none;\n			position: absolute;\n			width: 100%;\n			height: 100%;\n			/* left: -100%; */\n			left: 0;\n			top: 0;\n\n			background-image: linear-gradient(\n				to bottom left,\n				var(--color-1),\n				var(--color-2),\n				var(--color-1)\n			);\n			animation: _mask-running_1tu05_1 2s linear infinite;\n		}\n		&::after {\n			content: '';\n			z-index: -1;\n			pointer-events: none;\n			position: absolute;\n			width: 100%;\n			height: 100%;\n			left: 0;\n			top: 0;\n\n			background-image: linear-gradient(\n				to bottom left,\n				var(--color-2),\n				var(--color-1),\n				var(--color-2)\n			);\n			animation: _mask-running_1tu05_1 2s linear infinite;\n			animation-delay: 1s;\n		}\n	}\n}\n\n@keyframes _mask-running_1tu05_1 {\n	from {\n		transform: translateX(-100%);\n	}\n	to {\n		transform: translateX(100%);\n	}\n}\n\n/* 控制栏 */\n._header_1tu05_99 {\n	display: flex;\n	align-items: center;\n	justify-content: space-between;\n	padding: 8px 12px;\n	user-select: none;\n\n	position: absolute;\n	inset: 0;\n\n	cursor: pointer;\n	flex-shrink: 0; /* 防止 header 被压缩 */\n\n	background: rgba(0, 0, 0, 0.5);\n	backdrop-filter: blur(10px);\n	border-radius: var(--border-radius);\n	background-clip: padding-box;\n\n	box-shadow:\n		0 0 0px 2px rgba(255, 255, 255, 0.4),\n		0 0 5px 1px rgba(255, 255, 255, 0.3);\n\n	._statusSection_1tu05_121 {\n		display: flex;\n		align-items: center;\n		gap: 8px;\n		flex: 1;\n		min-height: 24px; /* 确保垂直居中 */\n\n		._indicator_1tu05_128 {\n			width: 6px;\n			height: 6px;\n			border-radius: 50%;\n			background: rgba(255, 255, 255, 0.5);\n			flex-shrink: 0;\n			animation: none; /* 默认无动画 */\n\n			/* 运行状态 - 有动画 */\n			&._thinking_1tu05_137 {\n				background: rgb(57, 182, 255);\n				animation: _pulse_1tu05_1 0.8s ease-in-out infinite;\n			}\n\n			&._tool_executing_1tu05_142 {\n				background: rgb(189, 69, 251);\n				animation: _pulse_1tu05_1 0.6s ease-in-out infinite;\n			}\n\n			&._retry_1tu05_147 {\n				background: rgb(255, 214, 0);\n				animation: _retryPulse_1tu05_1 1s ease-in-out infinite;\n			}\n\n			/* 静止状态 - 无动画 */\n			&._completed_1tu05_153,\n			&._input_1tu05_154,\n			&._output_1tu05_155 {\n				background: rgb(34, 197, 94);\n				animation: none;\n			}\n\n			&._error_1tu05_160 {\n				background: rgb(239, 68, 68);\n				animation: none;\n			}\n		}\n\n		._statusText_1tu05_166 {\n			color: white;\n			font-size: 12px;\n			line-height: 1;\n			font-weight: 500;\n			transition: all 0.3s ease-in-out;\n			position: relative;\n			overflow: hidden;\n			display: flex;\n			align-items: center;\n			min-height: 24px; /* 确保垂直居中 */\n\n			&._fadeOut_1tu05_178 {\n				animation: _statusTextFadeOut_1tu05_1 0.3s ease forwards;\n			}\n\n			&._fadeIn_1tu05_182 {\n				animation: _statusTextFadeIn_1tu05_1 0.3s ease forwards;\n			}\n		}\n	}\n\n	._controls_1tu05_188 {\n		display: flex;\n		align-items: center;\n		gap: 4px;\n\n		._controlButton_1tu05_193 {\n			width: 24px;\n			height: 24px;\n			border: none;\n			border-radius: 4px;\n			background: rgba(255, 255, 255, 0.1);\n			color: white;\n			cursor: pointer;\n			display: flex;\n			align-items: center;\n			justify-content: center;\n			font-size: 12px;\n			line-height: 1;\n\n			&:hover {\n				background: rgba(255, 255, 255, 0.2);\n			}\n		}\n\n		._stopButton_1tu05_212 {\n			background: rgba(239, 68, 68, 0.2);\n			color: rgb(255, 41, 41);\n			font-weight: 600;\n\n			&:hover {\n				background: rgba(239, 68, 68, 0.3);\n			}\n		}\n	}\n}\n\n@keyframes _statusTextFadeIn_1tu05_1 {\n	0% {\n		opacity: 0;\n		transform: translateY(5px);\n	}\n	100% {\n		opacity: 1;\n		transform: translateY(0);\n	}\n}\n\n@keyframes _statusTextFadeOut_1tu05_1 {\n	0% {\n		opacity: 1;\n		transform: translateY(0);\n	}\n	100% {\n		opacity: 0;\n		transform: translateY(-5px);\n	}\n}\n\n._historySectionWrapper_1tu05_246 {\n	position: absolute;\n	width: var(--history-width);\n	bottom: var(--height);\n	left: var(--side-space);\n	z-index: -2;\n\n	padding-top: 0px;\n	visibility: collapse;\n	overflow: hidden;\n\n	transition: all 0.2s;\n\n	background: rgba(2, 0, 20, 0.5);\n	/* background: rgba(186, 186, 186, 0.2); */\n	backdrop-filter: blur(10px);\n\n	text-shadow: 0 0 1px rgba(0, 0, 0, 0.2);\n\n	border-top-left-radius: calc(var(--border-radius) + 4px);\n	border-top-right-radius: calc(var(--border-radius) + 4px);\n\n	/* border: 2px solid rgba(255, 255, 255, 0.8); */\n	border: 2px solid rgba(255, 255, 255, 0.4);\n	box-shadow: 0 4px 16px rgba(0, 0, 0, 0.6);\n\n	/* @media (prefers-color-scheme: dark) {\n		box-shadow:\n			0 8px 32px 0 rgba(0, 0, 0, 0.85),\n			0 2px 12px 0 rgba(57, 182, 255, 0.1);\n	} */\n\n	._expanded_1tu05_278 & {\n		padding-top: 8px;\n		visibility: visible;\n	}\n\n	._historySection_1tu05_246 {\n		position: relative;\n		overflow-y: auto;\n		overscroll-behavior: contain;\n		scrollbar-width: none;\n		max-height: 0;\n		padding-inline: 8px;\n\n		transition: max-height 0.2s;\n\n		._expanded_1tu05_278 & {\n			max-height: min(500px, calc(100vh - 200px - var(--height)));\n		}\n\n		._historyItem_1tu05_297 {\n			/* backdrop-filter: blur(10px); */\n			padding: 8px 10px;\n			margin-bottom: 6px;\n			background: linear-gradient(135deg, rgba(255, 255, 255, 0.08), rgba(255, 255, 255, 0.03));\n			border-radius: 8px;\n			border-left: 2px solid rgba(57, 182, 255, 0.5);\n			font-size: 12px;\n			color: white;\n			/* color: black; */\n			line-height: 1.3;\n			position: relative;\n			overflow: hidden;\n\n			/* 微妙的内阴影 */\n			box-shadow:\n				inset 0 1px 0 rgba(255, 255, 255, 0.1),\n				0 1px 3px rgba(0, 0, 0, 0.1);\n\n			&::before {\n				content: '';\n				position: absolute;\n				top: 0;\n				left: 0;\n				right: 0;\n				height: 1px;\n				background: linear-gradient(90deg, transparent, rgba(255, 255, 255, 0.2), transparent);\n			}\n\n			&:hover {\n				background: linear-gradient(135deg, rgba(255, 255, 255, 0.12), rgba(255, 255, 255, 0.06));\n				/* transform: translateY(-1px); */\n				box-shadow:\n					inset 0 1px 0 rgba(255, 255, 255, 0.15),\n					0 2px 4px rgba(0, 0, 0, 0.15);\n			}\n\n			&:last-child {\n				margin-bottom: 10px;\n			}\n\n			&._completed_1tu05_153,\n			&._input_1tu05_154,\n			&._output_1tu05_155 {\n				border-left-color: rgb(34, 197, 94);\n				background: linear-gradient(135deg, rgba(34, 197, 94, 0.1), rgba(34, 197, 94, 0.05));\n			}\n\n			&._error_1tu05_160 {\n				border-left-color: rgb(239, 68, 68);\n				background: linear-gradient(135deg, rgba(239, 68, 68, 0.1), rgba(239, 68, 68, 0.05));\n			}\n\n			&._retry_1tu05_147 {\n				border-left-color: rgb(255, 214, 0);\n				background: linear-gradient(135deg, rgba(255, 214, 0, 0.1), rgba(255, 214, 0, 0.05));\n			}\n\n			&._observation_1tu05_355 {\n				border-left-color: rgb(147, 51, 234);\n				background: linear-gradient(135deg, rgba(147, 51, 234, 0.1), rgba(147, 51, 234, 0.05));\n			}\n\n			&._question_1tu05_360 {\n				border-left-color: rgb(255, 159, 67);\n				background: linear-gradient(135deg, rgba(255, 159, 67, 0.15), rgba(255, 159, 67, 0.08));\n			}\n\n			/* 突出显示 done 成功结果 */\n			&._doneSuccess_1tu05_366 {\n				background: linear-gradient(\n					135deg,\n					rgba(34, 197, 94, 0.25),\n					rgba(34, 197, 94, 0.15),\n					rgba(34, 197, 94, 0.08)\n				);\n				border: none;\n				border-left: 4px solid rgb(34, 197, 94);\n				box-shadow:\n					0 4px 12px rgba(34, 197, 94, 0.3),\n					inset 0 1px 0 rgba(255, 255, 255, 0.2),\n					0 0 20px rgba(34, 197, 94, 0.1);\n				font-weight: 600;\n				color: rgb(220, 252, 231);\n				padding: 10px 12px;\n				margin-bottom: 8px;\n				border-radius: 8px;\n				position: relative;\n				overflow: hidden;\n\n				&::before {\n					background: linear-gradient(90deg, transparent, rgba(34, 197, 94, 0.4), transparent);\n				}\n\n				&::after {\n					content: '';\n					position: absolute;\n					top: 0;\n					left: -100%;\n					width: 100%;\n					height: 100%;\n					background: linear-gradient(90deg, transparent, rgba(255, 255, 255, 0.1), transparent);\n					animation: _shimmer_1tu05_1 2s ease-in-out infinite;\n				}\n\n				._historyContent_1tu05_402 {\n					._statusIcon_1tu05_403 {\n						font-size: 16px;\n						animation: _celebrate_1tu05_1 0.8s ease-in-out;\n						filter: drop-shadow(0 2px 4px rgba(34, 197, 94, 0.5));\n					}\n				}\n			}\n\n			/* 突出显示 done 失败结果 */\n			&._doneError_1tu05_412 {\n				background: linear-gradient(\n					135deg,\n					rgba(239, 68, 68, 0.25),\n					rgba(239, 68, 68, 0.15),\n					rgba(239, 68, 68, 0.08)\n				);\n				border: none;\n				border-left: 4px solid rgb(239, 68, 68);\n				box-shadow:\n					0 4px 12px rgba(239, 68, 68, 0.3),\n					inset 0 1px 0 rgba(255, 255, 255, 0.2),\n					0 0 20px rgba(239, 68, 68, 0.1);\n				font-weight: 600;\n				color: rgb(254, 226, 226);\n				padding: 10px 12px;\n				margin-bottom: 8px;\n				border-radius: 8px;\n				position: relative;\n				overflow: hidden;\n\n				&::before {\n					background: linear-gradient(90deg, transparent, rgba(239, 68, 68, 0.4), transparent);\n				}\n\n				._historyContent_1tu05_402 {\n					._statusIcon_1tu05_403 {\n						font-size: 16px;\n						filter: drop-shadow(0 2px 4px rgba(239, 68, 68, 0.5));\n					}\n				}\n			}\n\n			._historyContent_1tu05_402 {\n				display: flex;\n				align-items: flex-start;\n				gap: 8px;\n\n				word-break: break-all;\n				white-space: pre-wrap;\n\n				/* overflow-x: auto; */\n\n				._statusIcon_1tu05_403 {\n					font-size: 12px;\n					flex-shrink: 0;\n					line-height: 1;\n					transition: all 0.3s ease;\n				}\n\n				._reflectionLines_1tu05_462 {\n					display: flex;\n					flex-direction: column;\n					gap: 4px;\n				}\n			}\n\n			._historyMeta_1tu05_469 {\n				font-size: 10px;\n				color: rgba(255, 255, 255, 0.6);\n				/* color: rgb(61, 61, 61); */\n				margin-top: 8px;\n				line-height: 1;\n			}\n		}\n	}\n}\n\n/* 动画关键帧 - 更快的闪烁 */\n@keyframes _pulse_1tu05_1 {\n	0%,\n	100% {\n		opacity: 1;\n		transform: scale(1);\n	}\n	50% {\n		opacity: 0.4;\n		transform: scale(1.3);\n	}\n}\n\n/* 重试动画 - 旋转脉冲 */\n@keyframes _retryPulse_1tu05_1 {\n	0%,\n	100% {\n		opacity: 1;\n		transform: scale(1) rotate(0deg);\n	}\n	25% {\n		opacity: 0.6;\n		transform: scale(1.2) rotate(90deg);\n	}\n	50% {\n		opacity: 0.8;\n		transform: scale(1.1) rotate(180deg);\n	}\n	75% {\n		opacity: 0.6;\n		transform: scale(1.2) rotate(270deg);\n	}\n}\n\n/* 庆祝动画 */\n@keyframes _celebrate_1tu05_1 {\n	0%,\n	100% {\n		transform: scale(1);\n	}\n	25% {\n		transform: scale(1.2) rotate(-5deg);\n	}\n	75% {\n		transform: scale(1.2) rotate(5deg);\n	}\n}\n\n/* done 卡片的光泽效果 */\n@keyframes _shimmer_1tu05_1 {\n	0% {\n		left: -100%;\n	}\n	100% {\n		left: 100%;\n	}\n}\n\n/* 输入区域样式 */\n._inputSectionWrapper_1tu05_539 {\n	position: absolute;\n	width: var(--history-width);\n	top: var(--height);\n	left: var(--side-space);\n	z-index: -1;\n\n	visibility: visible;\n	overflow: hidden;\n\n	height: 48px;\n\n	transition: all 0.2s;\n\n	background: rgba(186, 186, 186, 0.2);\n	backdrop-filter: blur(10px);\n\n	border-bottom-left-radius: calc(var(--border-radius) + 4px);\n	border-bottom-right-radius: calc(var(--border-radius) + 4px);\n\n	border: 2px solid rgba(255, 255, 255, 0.3);\n	box-shadow: 0 1px 16px rgba(0, 0, 0, 0.4);\n\n	&._hidden_1tu05_562 {\n		visibility: collapse;\n		height: 0;\n	}\n\n	._inputSection_1tu05_539 {\n		display: flex;\n		align-items: center;\n		gap: 4px;\n		padding: 8px 8px;\n\n		._taskInput_1tu05_573 {\n			flex: 1;\n			background: rgba(255, 255, 255, 0.4);\n			border: 1px solid rgba(255, 255, 255, 0.3);\n			border-radius: 10px;\n			padding-inline: 10px;\n			color: rgb(20, 20, 20);\n			font-size: 12px;\n			height: 28px;\n			line-height: 1;\n			outline: none;\n			transition: all 0.2s ease;\n\n			/* text-shadow: 0 0 2px rgba(255, 255, 255, 0.8); */\n\n			/* border-color: rgba(57, 182, 255, 0.3); */\n\n			&::placeholder {\n				color: rgb(53, 53, 53);\n			}\n\n			&:focus {\n				background: rgba(255, 255, 255, 0.8);\n				border-color: rgba(57, 182, 255, 0.6);\n				box-shadow: 0 0 0 2px rgba(57, 182, 255, 0.2);\n			}\n		}\n	}\n}"));			document.head.appendChild(elementStyle);		}	} catch (e) {		console.error("vite-plugin-css-injected-by-js", e);	}})();
var locales = {
	"en-US": { ui: {
		panel: {
			ready: "Ready",
			thinking: "Thinking...",
			taskInput: "Enter new task, describe steps in detail, press Enter to submit",
			userAnswerPrompt: "Please answer the question above, press Enter to submit",
			taskTerminated: "Task terminated",
			taskCompleted: "Task completed",
			userAnswer: "User answer: {{input}}",
			question: "Question: {{question}}",
			waitingPlaceholder: "Waiting for task to start...",
			stop: "Stop",
			close: "Close",
			expand: "Expand history",
			collapse: "Collapse history",
			step: "Step {{number}}"
		},
		tools: {
			clicking: "Clicking element [{{index}}]...",
			inputting: "Inputting text to element [{{index}}]...",
			selecting: "Selecting option \"{{text}}\"...",
			scrolling: "Scrolling page...",
			waiting: "Waiting {{seconds}} seconds...",
			askingUser: "Asking user...",
			done: "Task done",
			clicked: "🖱️ Clicked element [{{index}}]",
			inputted: "⌨️ Inputted text \"{{text}}\"",
			selected: "☑️ Selected option \"{{text}}\"",
			scrolled: "🛞 Page scrolled",
			waited: "⌛️ Wait completed",
			executing: "Executing {{toolName}}...",
			resultSuccess: "success",
			resultFailure: "failed",
			resultError: "error"
		},
		errors: {
			elementNotFound: "No interactive element found at index {{index}}",
			taskRequired: "Task description is required",
			executionFailed: "Task execution failed",
			notInputElement: "Element is not an input or textarea",
			notSelectElement: "Element is not a select element",
			optionNotFound: "Option \"{{text}}\" not found"
		}
	} },
	"zh-CN": { ui: {
		panel: {
			ready: "准备就绪",
			thinking: "正在思考...",
			taskInput: "输入新任务，详细描述步骤，回车提交",
			userAnswerPrompt: "请回答上面问题，回车提交",
			taskTerminated: "任务已终止",
			taskCompleted: "任务结束",
			userAnswer: "用户回答: {{input}}",
			question: "询问: {{question}}",
			waitingPlaceholder: "等待任务开始...",
			stop: "终止",
			close: "关闭",
			expand: "展开历史",
			collapse: "收起历史",
			step: "步骤 {{number}}"
		},
		tools: {
			clicking: "正在点击元素 [{{index}}]...",
			inputting: "正在输入文本到元素 [{{index}}]...",
			selecting: "正在选择选项 \"{{text}}\"...",
			scrolling: "正在滚动页面...",
			waiting: "等待 {{seconds}} 秒...",
			askingUser: "正在询问用户...",
			done: "结束任务",
			clicked: "🖱️ 已点击元素 [{{index}}]",
			inputted: "⌨️ 已输入文本 \"{{text}}\"",
			selected: "☑️ 已选择选项 \"{{text}}\"",
			scrolled: "🛞 页面滚动完成",
			waited: "⌛️ 等待完成",
			executing: "正在执行 {{toolName}}...",
			resultSuccess: "成功",
			resultFailure: "失败",
			resultError: "错误"
		},
		errors: {
			elementNotFound: "未找到索引为 {{index}} 的交互元素",
			taskRequired: "任务描述不能为空",
			executionFailed: "任务执行失败",
			notInputElement: "元素不是输入框或文本域",
			notSelectElement: "元素不是选择框",
			optionNotFound: "未找到选项 \"{{text}}\""
		}
	} }
};
//#endregion
//#region src/i18n/index.ts
var I18n = class {
	language;
	translations;
	constructor(language = "en-US") {
		this.language = language in locales ? language : "en-US";
		this.translations = locales[this.language];
	}
	t(key, params) {
		const value = this.getNestedValue(this.translations, key);
		if (!value) {
			console.warn(`Translation key "${key}" not found for language "${this.language}"`);
			return key;
		}
		if (params) return this.interpolate(value, params);
		return value;
	}
	getNestedValue(obj, path) {
		return path.split(".").reduce((current, key) => current?.[key], obj);
	}
	interpolate(template, params) {
		return template.replace(/\{\{(\w+)\}\}/g, (match, key) => {
			return params[key] != null ? params[key].toString() : match;
		});
	}
	getLanguage() {
		return this.language;
	}
};
//#endregion
//#region src/utils.ts
function truncate(text, maxLength) {
	if (text.length > maxLength) return text.substring(0, maxLength) + "...";
	return text;
}
/**
* Escape HTML special characters to prevent XSS and rendering issues
*/
function escapeHtml(text) {
	return text.replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;").replace(/"/g, "&quot;").replace(/'/g, "&#039;");
}
var Panel_module_default = {
	wrapper: "_wrapper_1tu05_1",
	"mask-running": "_mask-running_1tu05_1",
	background: "_background_1tu05_39",
	header: "_header_1tu05_99",
	pulse: "_pulse_1tu05_1",
	retryPulse: "_retryPulse_1tu05_1",
	statusTextFadeOut: "_statusTextFadeOut_1tu05_1",
	statusTextFadeIn: "_statusTextFadeIn_1tu05_1",
	statusSection: "_statusSection_1tu05_121",
	indicator: "_indicator_1tu05_128",
	thinking: "_thinking_1tu05_137",
	tool_executing: "_tool_executing_1tu05_142",
	retry: "_retry_1tu05_147",
	completed: "_completed_1tu05_153",
	input: "_input_1tu05_154",
	output: "_output_1tu05_155",
	error: "_error_1tu05_160",
	statusText: "_statusText_1tu05_166",
	fadeOut: "_fadeOut_1tu05_178",
	fadeIn: "_fadeIn_1tu05_182",
	controls: "_controls_1tu05_188",
	controlButton: "_controlButton_1tu05_193",
	stopButton: "_stopButton_1tu05_212",
	historySectionWrapper: "_historySectionWrapper_1tu05_246",
	shimmer: "_shimmer_1tu05_1",
	celebrate: "_celebrate_1tu05_1",
	expanded: "_expanded_1tu05_278",
	historySection: "_historySection_1tu05_246",
	historyItem: "_historyItem_1tu05_297",
	observation: "_observation_1tu05_355",
	question: "_question_1tu05_360",
	doneSuccess: "_doneSuccess_1tu05_366",
	historyContent: "_historyContent_1tu05_402",
	statusIcon: "_statusIcon_1tu05_403",
	doneError: "_doneError_1tu05_412",
	reflectionLines: "_reflectionLines_1tu05_462",
	historyMeta: "_historyMeta_1tu05_469",
	inputSectionWrapper: "_inputSectionWrapper_1tu05_539",
	hidden: "_hidden_1tu05_562",
	inputSection: "_inputSection_1tu05_539",
	taskInput: "_taskInput_1tu05_573"
};
//#endregion
//#region src/panel/cards.ts
/**
* Card HTML generation utilities for Panel
*/
/** Create a single history card */
function createCard({ icon, content, meta, type }) {
	const typeClass = type ? Panel_module_default[type] : "";
	const contentHtml = Array.isArray(content) ? `<div class="${Panel_module_default.reflectionLines}">${content.map((line) => `<span>${escapeHtml(line)}</span>`).join("")}</div>` : `<span>${escapeHtml(content)}</span>`;
	return `
		<div class="${Panel_module_default.historyItem} ${typeClass}">
			<div class="${Panel_module_default.historyContent}">
				<span class="${Panel_module_default.statusIcon}">${icon}</span>
				${contentHtml}
			</div>
			${meta ? `<div class="${Panel_module_default.historyMeta}">${meta}</div>` : ""}
		</div>
	`;
}
/** Create reflection lines from reflection object */
function createReflectionLines(reflection) {
	const lines = [];
	if (reflection.evaluation_previous_goal) lines.push(`🔍 ${reflection.evaluation_previous_goal}`);
	if (reflection.memory) lines.push(`💾 ${reflection.memory}`);
	if (reflection.next_goal) lines.push(`🎯 ${reflection.next_goal}`);
	return lines;
}
//#endregion
//#region src/panel/Panel.ts
/**
* Agent control panel
*
* Architecture:
* - History list: renders directly from agent.history (historical events)
* - Header bar: shows activity events (transient state) and agent status
*
* This separation ensures data consistency - history is the single source of truth
* for what has been done, while activity shows what is happening now.
*/
var Panel = class {
	#wrapper;
	#indicator;
	#statusText;
	#historySection;
	#expandButton;
	#actionButton;
	#inputSection;
	#taskInput;
	#agent;
	#config;
	#isExpanded = false;
	#i18n;
	#userAnswerResolver = null;
	#isWaitingForUserAnswer = false;
	#headerUpdateTimer = null;
	#pendingHeaderText = null;
	#isAnimating = false;
	#onStatusChange = () => this.#handleStatusChange();
	#onHistoryChange = () => this.#handleHistoryChange();
	#onActivity = (e) => this.#handleActivity(e.detail);
	#onAgentDispose = () => this.dispose();
	get wrapper() {
		return this.#wrapper;
	}
	/**
	* Create a Panel bound to an agent
	* @param agent - Agent instance that implements PanelAgentAdapter
	* @param config - Optional panel configuration
	*/
	constructor(agent, config = {}) {
		this.#agent = agent;
		this.#config = config;
		this.#i18n = new I18n(config.language ?? "en-US");
		this.#agent.onAskUser = (question, options) => this.#askUser(question, options?.signal);
		this.#wrapper = this.#createWrapper();
		this.#indicator = this.#wrapper.querySelector(`.${Panel_module_default.indicator}`);
		this.#statusText = this.#wrapper.querySelector(`.${Panel_module_default.statusText}`);
		this.#historySection = this.#wrapper.querySelector(`.${Panel_module_default.historySection}`);
		this.#expandButton = this.#wrapper.querySelector(`.${Panel_module_default.expandButton}`);
		this.#actionButton = this.#wrapper.querySelector(`.${Panel_module_default.stopButton}`);
		this.#inputSection = this.#wrapper.querySelector(`.${Panel_module_default.inputSectionWrapper}`);
		this.#taskInput = this.#wrapper.querySelector(`.${Panel_module_default.taskInput}`);
		this.#agent.addEventListener("statuschange", this.#onStatusChange);
		this.#agent.addEventListener("historychange", this.#onHistoryChange);
		this.#agent.addEventListener("activity", this.#onActivity);
		this.#agent.addEventListener("dispose", this.#onAgentDispose);
		this.#setupEventListeners();
		this.#startHeaderUpdateLoop();
		this.#showInputArea();
		this.hide();
	}
	/** Handle agent status change */
	#handleStatusChange() {
		const status = this.#agent.status;
		const failed = status === "completed" && this.#agent.lastResult?.success === false;
		this.#updateStatusIndicator(failed ? "error" : status);
		if (status === "running") {
			this.#actionButton.textContent = "■";
			this.#actionButton.title = this.#i18n.t("ui.panel.stop");
		} else {
			this.#actionButton.textContent = "X";
			this.#actionButton.title = this.#i18n.t("ui.panel.close");
		}
		if (status === "running") {
			this.show();
			this.#hideInputArea();
		}
		if (status === "completed" || status === "error" || status === "stopped") {
			if (!this.#isExpanded) this.#expand();
			if (this.#shouldShowInputArea()) this.#showInputArea();
		}
	}
	/** Handle agent history change - re-render history list from agent.history */
	#handleHistoryChange() {
		this.#renderHistory();
	}
	/**
	* Handle agent activity - transient state for immediate UI feedback
	* Activity events are NOT persisted in history, only used for header bar updates
	*/
	#handleActivity(activity) {
		switch (activity.type) {
			case "thinking":
				this.#pendingHeaderText = this.#i18n.t("ui.panel.thinking");
				this.#updateStatusIndicator("thinking");
				break;
			case "executing":
				this.#pendingHeaderText = this.#getToolExecutingText(activity.tool, activity.input);
				this.#updateStatusIndicator("executing");
				break;
			case "executed":
				this.#pendingHeaderText = truncate(activity.output, 50);
				break;
			case "retrying":
				this.#pendingHeaderText = `Retrying (${activity.attempt}/${activity.maxAttempts})`;
				this.#updateStatusIndicator("retrying");
				break;
			case "error":
				this.#pendingHeaderText = truncate(activity.message, 50);
				this.#updateStatusIndicator("error");
		}
	}
	/**
	* Ask for user input (internal, called by agent via onAskUser).
	* Rejects when `signal` aborts (task stopped or disposed), cleaning up the
	* question card and pending state so the agent loop can settle.
	*/
	#askUser(question, signal) {
		return new Promise((resolve, reject) => {
			this.#isWaitingForUserAnswer = true;
			this.#userAnswerResolver = resolve;
			if (!this.#isExpanded) this.#expand();
			const tempCard = document.createElement("div");
			tempCard.innerHTML = createCard({
				icon: "❓",
				content: `Question: ${question}`,
				type: "question"
			});
			const cardElement = tempCard.firstElementChild;
			cardElement.setAttribute("data-temp-card", "true");
			this.#historySection.appendChild(cardElement);
			this.#scrollToBottom();
			this.#showInputArea(this.#i18n.t("ui.panel.userAnswerPrompt"));
			signal?.addEventListener("abort", () => {
				this.#removeTempCards();
				this.#isWaitingForUserAnswer = false;
				this.#userAnswerResolver = null;
				reject(signal.reason);
			}, { once: true });
		});
	}
	/** Remove temporary question cards (only direct children for safety) */
	#removeTempCards() {
		Array.from(this.#historySection.children).forEach((child) => {
			if (child.getAttribute("data-temp-card") === "true") child.remove();
		});
	}
	show() {
		this.wrapper.style.display = "block";
		this.wrapper.getBoundingClientRect();
		this.wrapper.style.opacity = "1";
		this.wrapper.style.transform = "translateX(-50%) translateY(0)";
	}
	hide() {
		this.wrapper.style.opacity = "0";
		this.wrapper.style.transform = "translateX(-50%) translateY(20px)";
		this.wrapper.style.display = "none";
	}
	reset() {
		this.#statusText.textContent = this.#i18n.t("ui.panel.ready");
		this.#updateStatusIndicator("thinking");
		this.#renderHistory();
		this.#collapse();
		this.#isWaitingForUserAnswer = false;
		this.#userAnswerResolver = null;
		this.#showInputArea();
	}
	expand() {
		this.#expand();
	}
	collapse() {
		this.#collapse();
	}
	/**
	* Dispose panel and clean up event listeners
	*/
	dispose() {
		this.#agent.removeEventListener("statuschange", this.#onStatusChange);
		this.#agent.removeEventListener("historychange", this.#onHistoryChange);
		this.#agent.removeEventListener("activity", this.#onActivity);
		this.#agent.removeEventListener("dispose", this.#onAgentDispose);
		this.#isWaitingForUserAnswer = false;
		this.#stopHeaderUpdateLoop();
		this.wrapper.remove();
	}
	#getToolExecutingText(toolName, args) {
		const a = args;
		switch (toolName) {
			case "click_element_by_index": return this.#i18n.t("ui.tools.clicking", { index: a.index });
			case "input_text": return this.#i18n.t("ui.tools.inputting", { index: a.index });
			case "select_dropdown_option": return this.#i18n.t("ui.tools.selecting", { text: a.text });
			case "scroll": return this.#i18n.t("ui.tools.scrolling");
			case "wait": return this.#i18n.t("ui.tools.waiting", { seconds: a.seconds });
			case "ask_user": return this.#i18n.t("ui.tools.askingUser");
			case "done": return this.#i18n.t("ui.tools.done");
			default: return this.#i18n.t("ui.tools.executing", { toolName });
		}
	}
	/**
	* Action button handler: stop when running, close (dispose) when idle
	*/
	#handleActionButton() {
		if (this.#agent.status === "running") this.#agent.stop();
		else this.#agent.dispose();
	}
	/**
	* Submit task
	*/
	#submitTask() {
		const input = this.#taskInput.value.trim();
		if (!input) return;
		this.#hideInputArea();
		if (this.#isWaitingForUserAnswer) this.#handleUserAnswer(input);
		else this.#agent.execute(input);
	}
	/**
	* Handle user answer
	*/
	#handleUserAnswer(input) {
		this.#removeTempCards();
		this.#isWaitingForUserAnswer = false;
		if (this.#userAnswerResolver) {
			this.#userAnswerResolver(input);
			this.#userAnswerResolver = null;
		}
	}
	/**
	* Show input area
	*/
	#showInputArea(placeholder) {
		this.#taskInput.value = "";
		this.#taskInput.placeholder = placeholder || this.#i18n.t("ui.panel.taskInput");
		this.#inputSection.classList.remove(Panel_module_default.hidden);
		setTimeout(() => {
			this.#taskInput.focus();
		}, 100);
	}
	/**
	* Hide input area
	*/
	#hideInputArea() {
		this.#inputSection.classList.add(Panel_module_default.hidden);
	}
	/**
	* Check if input area should be shown
	*/
	#shouldShowInputArea() {
		if (this.#isWaitingForUserAnswer) return true;
		if (this.#agent.history.length === 0) return true;
		const status = this.#agent.status;
		if (status === "completed" || status === "error" || status === "stopped") return this.#config.promptForNextTask ?? true;
		return false;
	}
	#createWrapper() {
		const taskInputMaxLength = 1e3;
		const wrapper = document.createElement("div");
		wrapper.id = "page-agent-runtime_agent-panel";
		wrapper.className = Panel_module_default.wrapper;
		wrapper.setAttribute("data-browser-use-ignore", "true");
		wrapper.setAttribute("data-page-agent-ignore", "true");
		wrapper.innerHTML = `
			<div class="${Panel_module_default.background}"></div>
			<div class="${Panel_module_default.historySectionWrapper}">
				<div class="${Panel_module_default.historySection}">
					<div class="${Panel_module_default.historyItem}">
						<div class="${Panel_module_default.historyContent}">
							<span class="${Panel_module_default.statusIcon}">🧠</span>
							<span>${this.#i18n.t("ui.panel.waitingPlaceholder")}</span>
						</div>
					</div>
				</div>
			</div>
			<div class="${Panel_module_default.header}">
				<div class="${Panel_module_default.statusSection}">
					<div class="${Panel_module_default.indicator} ${Panel_module_default.thinking}"></div>
					<div class="${Panel_module_default.statusText}">${this.#i18n.t("ui.panel.ready")}</div>
				</div>
				<div class="${Panel_module_default.controls}">
					<button class="${Panel_module_default.controlButton} ${Panel_module_default.expandButton}" title="${this.#i18n.t("ui.panel.expand")}">
						▼
					</button>
					<button class="${Panel_module_default.controlButton} ${Panel_module_default.stopButton}" title="${this.#i18n.t("ui.panel.close")}">
						X
					</button>
				</div>
			</div>
			<div class="${Panel_module_default.inputSectionWrapper} ${Panel_module_default.hidden}">
				<div class="${Panel_module_default.inputSection}">
					<input 
						type="text" 
						class="${Panel_module_default.taskInput}" 
						maxlength="${taskInputMaxLength}"
					/>
				</div>
			</div>
		`;
		document.body.appendChild(wrapper);
		return wrapper;
	}
	#setupEventListeners() {
		this.wrapper.querySelector(`.${Panel_module_default.header}`).addEventListener("click", (e) => {
			if (e.target.closest(`.${Panel_module_default.controlButton}`)) return;
			this.#toggle();
		});
		this.#expandButton.addEventListener("click", (e) => {
			e.stopPropagation();
			this.#toggle();
		});
		this.#actionButton.addEventListener("click", (e) => {
			e.stopPropagation();
			this.#handleActionButton();
		});
		this.#taskInput.addEventListener("keydown", (e) => {
			if (e.isComposing) return;
			if (e.key === "Enter") {
				e.preventDefault();
				this.#submitTask();
			}
		});
		this.#inputSection.addEventListener("click", (e) => {
			e.stopPropagation();
		});
	}
	#toggle() {
		if (this.#isExpanded) this.#collapse();
		else this.#expand();
	}
	#expand() {
		this.#isExpanded = true;
		this.wrapper.classList.add(Panel_module_default.expanded);
		this.#expandButton.textContent = "▲";
	}
	#collapse() {
		this.#isExpanded = false;
		this.wrapper.classList.remove(Panel_module_default.expanded);
		this.#expandButton.textContent = "▼";
	}
	/**
	* Start periodic header update loop
	*/
	#startHeaderUpdateLoop() {
		this.#headerUpdateTimer = setInterval(() => {
			this.#checkAndUpdateHeader();
		}, 450);
	}
	/**
	* Stop periodic header update loop
	*/
	#stopHeaderUpdateLoop() {
		if (this.#headerUpdateTimer) {
			clearInterval(this.#headerUpdateTimer);
			this.#headerUpdateTimer = null;
		}
	}
	/**
	* Check if header needs update and trigger animation if not currently animating
	*/
	#checkAndUpdateHeader() {
		if (!this.#pendingHeaderText || this.#isAnimating) return;
		if (this.#statusText.textContent === this.#pendingHeaderText) {
			this.#pendingHeaderText = null;
			return;
		}
		const textToShow = this.#pendingHeaderText;
		this.#pendingHeaderText = null;
		this.#animateTextChange(textToShow);
	}
	/**
	* Animate text change with fade out/in effect
	*/
	#animateTextChange(newText) {
		this.#isAnimating = true;
		this.#statusText.classList.add(Panel_module_default.fadeOut);
		setTimeout(() => {
			this.#statusText.textContent = newText;
			this.#statusText.classList.remove(Panel_module_default.fadeOut);
			this.#statusText.classList.add(Panel_module_default.fadeIn);
			setTimeout(() => {
				this.#statusText.classList.remove(Panel_module_default.fadeIn);
				this.#isAnimating = false;
			}, 300);
		}, 150);
	}
	#updateStatusIndicator(type) {
		const variant = type === "running" ? "thinking" : type;
		this.#indicator.className = Panel_module_default.indicator;
		if (variant !== "idle" && variant !== "stopped") this.#indicator.classList.add(Panel_module_default[variant]);
	}
	#scrollToBottom() {
		setTimeout(() => {
			this.#historySection.scrollTop = this.#historySection.scrollHeight;
		}, 0);
	}
	/**
	* Render history directly from agent.history
	*
	* Renders:
	* 1. Task (first item, from agent.task)
	* 2. Reflection cards (evaluation, memory, next_goal)
	* 3. Tool execution with output
	* 4. Observations
	*/
	#renderHistory() {
		const items = [];
		const task = this.#agent.task;
		if (task) items.push(this.#createTaskCard(task));
		const history = this.#agent.history;
		for (const event of history) items.push(...this.#createHistoryCards(event));
		this.#historySection.innerHTML = items.join("");
		this.#scrollToBottom();
	}
	#createTaskCard(task) {
		return createCard({
			icon: "🎯",
			content: task,
			type: "input"
		});
	}
	/** Create cards for a history event */
	#createHistoryCards(event) {
		const cards = [];
		const meta = event.type === "step" && event.stepIndex !== void 0 ? this.#i18n.t("ui.panel.step", { number: (event.stepIndex + 1).toString() }) : void 0;
		if (event.type === "step") {
			if (event.reflection) {
				const lines = createReflectionLines(event.reflection);
				if (lines.length > 0) cards.push(createCard({
					icon: "🧠",
					content: lines,
					meta
				}));
			}
			const action = event.action;
			if (action) cards.push(...this.#createActionCards(action, meta));
		} else if (event.type === "observation") cards.push(createCard({
			icon: "👁️",
			content: event.content || "",
			meta,
			type: "observation"
		}));
		else if (event.type === "user_takeover") cards.push(createCard({
			icon: "👤",
			content: "User takeover",
			meta,
			type: "input"
		}));
		else if (event.type === "retry") {
			const retryInfo = `${event.message || "Retrying"} (${event.attempt}/${event.maxAttempts})`;
			cards.push(createCard({
				icon: "🔄",
				content: retryInfo,
				meta,
				type: "observation"
			}));
		} else if (event.type === "error") cards.push(createCard({
			icon: "❌",
			content: event.message || "Error",
			meta,
			type: "observation"
		}));
		return cards;
	}
	/** Create cards for an action */
	#createActionCards(action, meta) {
		const cards = [];
		if (action.name === "done") {
			const text = action.input.text || action.output || "";
			if (text) cards.push(createCard({
				icon: "🤖",
				content: text,
				meta,
				type: "output"
			}));
		} else if (action.name === "ask_user") {
			const input = action.input;
			const answer = action.output.replace(/^User answered:\s*/i, "");
			cards.push(createCard({
				icon: "❓",
				content: `Question: ${input.question || ""}`,
				meta,
				type: "question"
			}));
			cards.push(createCard({
				icon: "💬",
				content: `Answer: ${answer}`,
				meta,
				type: "input"
			}));
		} else {
			const toolText = this.#getToolExecutingText(action.name, action.input);
			cards.push(createCard({
				icon: "🔨",
				content: toolText,
				meta
			}));
			if (action.output?.length > 0) cards.push(createCard({
				icon: "🔨",
				content: action.output,
				meta,
				type: "output"
			}));
		}
		return cards;
	}
};
//#endregion
globalThis.BrowserPanel = { I18n, Panel };
})();
