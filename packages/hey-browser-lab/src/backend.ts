import {
	chromium,
	firefox,
	webkit,
	devices,
	type Browser,
	type BrowserContext,
	type BrowserContextOptions,
	type Page,
	type Dialog,
} from "playwright-core";
import { randomUUID } from "node:crypto";
import { mkdir } from "node:fs/promises";
import { resolve } from "node:path";
import {
	BrowserError,
	type BrowserBackend,
	type BrowserPage,
	type BrowserEvent,
	type Command,
} from "./protocol.ts";
import playwrightPackage from "playwright-core/package.json" with {
	type: "json",
};

export type LabEngine = "chrome" | "chromium" | "firefox" | "webkit";
export const labEngines: LabEngine[] = [
	"chromium",
	"firefox",
	"webkit",
	"chrome",
];
export const engineTypes = { chrome: chromium, chromium, firefox, webkit };

/** Playwright and the native backend supply browser I/O; Rust owns sessions. */
export class LabBackend implements BrowserBackend {
	readonly supportsEphemeralSessions = true;
	readonly supportsEngineSelection = true;
	private pages = new Set<LabPage>();
	private stopped = false;
	async open(
		options: Parameters<BrowserBackend["open"]>[0] = {},
	): Promise<BrowserPage> {
		if (this.stopped) throw new BrowserError("Browser lab is closed", 503);
		if (options.passkeys)
			throw new BrowserError(
				"Local passkeys are available in workspace browsers",
				422,
			);
		const profile = options.profile ?? "desktop";
		if (!["desktop", "iphone", "android"].includes(profile))
			throw new BrowserError("Unknown browser profile");
		const device = profile === "iphone" ? devices["iPhone 13"] : profile === "android" ? devices["Pixel 7"] : undefined;
		const engine = options.engine ?? device?.defaultBrowserType ?? "chromium";
		if (!labEngines.includes(engine))
			throw new BrowserError("Unknown browser engine", 400);
		if ((profile === "iphone" && engine !== "webkit") ||
			(profile === "android" && engine !== "chromium" && engine !== "chrome"))
			throw new BrowserError("iPhone requires WebKit; Android requires Chromium or Chrome");
		const scratch = resolve("scratch");
		await mkdir(scratch, { recursive: true, mode: 0o700 });
		const browser = await engineTypes[engine]
			.launch({
				// Use the server's virtual display for Chromium's normal browser mode.
				headless: !(process.platform === "linux" && process.env.DISPLAY &&
					(engine === "chrome" || engine === "chromium")),
				timeout: 20_000,
				...(engine === "chrome" ? { channel: "chrome" } : {}),
				// The automation profile disables ICC conversion; match ordinary Firefox.
				...(engine === "firefox"
					? { firefoxUserPrefs: { "gfx.color_management.mode": 2 } }
					: {}),
				env: { ...process.env, TMPDIR: scratch },
			})
			.catch((error) => {
				throw new BrowserError(
					`Could not start ${engine}. Run hey-boss browser-lab setup and hey-boss browser-lab doctor on the server. ${error instanceof Error ? error.message : "Browser launch failed"}`,
					503,
				);
			});
		try {
			const contextOptions: BrowserContextOptions = {
				...(device ?? { viewport: { width: 1280, height: 800 } }),
				acceptDownloads: false,
			};
			const context = await browser.newContext(contextOptions);
			const page = await context.newPage();
			// Public bind() shares contexts across clients. launchServer() isolates them.
			// Keep its Unix socket private; authenticated WebSockets terminate at lab-server.
			const { endpoint } = await browser.bind(`browser-lab-${randomUUID()}`);
			if (this.stopped) throw new BrowserError("Browser lab is closed", 503);
			const owner = new LabPage(browser, context, page, engine, profile, contextOptions, endpoint, () =>
				this.pages.delete(owner),
			);
			this.pages.add(owner);
			return owner;
		} catch (error) {
			await browser.close();
			throw error;
		}
	}
	async close() {
		this.stopped = true;
		const results = await Promise.allSettled([
			...[...this.pages].map((page) => page.close()),
		]);
		const failure = results.find((result) => result.status === "rejected");
		if (failure?.status === "rejected") throw failure.reason;
	}
}

export class LabPage implements BrowserPage {
	readonly automation: NonNullable<BrowserPage["automation"]>;
	private tabs = new Map<Page, { id: string; title: string }>();
	private dialogs = new Map<Page, { id: string; dialog: Dialog }>();
	private dialogHandlers = new Map<Page, (dialog: Dialog) => void>();
	private manual = false;
	private listeners = new Set<(event: BrowserEvent) => void>();
	private timer?: ReturnType<typeof setTimeout>;
	private capturing = false;
	private closed = false;
	private closing?: Promise<void>;
	private active: Page;
	private pressed = new Set<string>();
	constructor(
		private browser: Browser,
		private context: BrowserContext,
		page: Page,
		engine: LabEngine,
		readonly profile: "desktop" | "iphone" | "android",
		private contextOptions: BrowserContextOptions,
		socketPath: string,
		private disposed: () => void,
	) {
		this.active = page;
		this.automation = {
			engine,
			version: browser.version(),
			playwrightVersion: playwrightPackage.version,
			socketPath,
			connections: new Set(),
		};
		this.discover();
		browser.on("disconnected", () => {
			this.closed = true;
			this.stopFrames();
			this.disconnectTests();
			this.emit({ type: "closed" });
		});
	}
	private discover() {
		for (const context of this.browser.contexts()) {
			for (const page of context.pages()) {
				if (this.tabs.has(page)) continue;
				if (this.tabs.size >= 64)
					throw new BrowserError(
						"Browser session has reached its 64-tab limit",
						429,
					);
				const tab = { id: randomUUID(), title: "" };
				this.tabs.set(page, tab);
				page.on("domcontentloaded", () => {
					void page
						.locator("title")
						.textContent({ timeout: 500 })
						.then((title) => {
							tab.title = title ?? "";
						})
						.catch(() => {});
				});
				this.active = page;
				if (this.manual) this.watchDialogs(page);
				page.on("close", () => {
					this.tabs.delete(page);
					this.dialogs.delete(page);
					this.dialogHandlers.delete(page);
				});
			}
		}
		if (this.active.isClosed())
			this.active = [...this.tabs.keys()].at(-1) ?? this.active;
	}
	private page() {
		if (this.closed || !this.browser.isConnected())
			throw new BrowserError(
				"Browser process stopped; close this session and open another",
				410,
			);
		this.discover();
		if (this.active.isClosed())
			throw new BrowserError("No open tabs; open a new tab", 409);
		return this.active;
	}
	private async state() {
		this.discover();
		const page = this.active;
		const entry = this.dialogs.get(page);
		return {
			activeId: this.tabs.get(page)?.id,
			title: this.tabs.get(page)?.title ?? "",
			url: page.isClosed() ? "" : page.url(),
			tabs: [...this.tabs].map(([page, tab]) => ({
				id: tab.id,
				title: tab.title || page.url(),
				url: page.url(),
			})),
			...(entry
				? {
						dialog: {
							id: entry.id,
							tabId: this.tabs.get(page)?.id,
							type: entry.dialog.type(),
							message: entry.dialog.message(),
							defaultValue: entry.dialog.defaultValue(),
						},
					}
				: {}),
		};
	}
	private captureInFlight?: ReturnType<LabPage["captureFrame"]>;
	private capture() {
		return (this.captureInFlight ??= this.captureFrame().finally(() => {
			this.captureInFlight = undefined;
		}));
	}
	private async captureFrame() {
		const page = this.page(),
			tab = this.tabs.get(page)!;
		const viewport = await page
			.locator("html")
			.evaluate(() => ({
				width: visualViewport?.width ?? innerWidth,
				height: visualViewport?.height ?? innerHeight,
				deviceScaleFactor: devicePixelRatio,
			}), undefined, {
				timeout: 2_000,
			});
		const size = page.viewportSize() ?? { width: Math.ceil(viewport.width), height: Math.ceil(viewport.height) };
		let timer: ReturnType<typeof setTimeout> | undefined;
		// A live viewer must show partially loaded pages. screenshot() waits for
		// document.fonts.ready, which can remain pending behind a stalled image.
		// The public frame stream reads compositor pixels without altering the page
		// or changing the screenshot behavior of connected Playwright test clients.
		const data = await new Promise<Buffer>((resolve, reject) => {
			timer = setTimeout(
				() =>
					reject(
						new BrowserError("Browser display did not produce a frame", 504),
					),
				3_000,
			);
			void page.screencast
				.start({
					size,
					quality: 90,
					onFrame: ({ data }) => {
						resolve(data);
					},
				})
				.catch(reject);
		}).finally(async () => {
			clearTimeout(timer);
			await page.screencast.stop();
		});
		if (page !== this.active || page.isClosed())
			throw new BrowserError("Tab changed during capture", 409);
		const encoded = data.toString("base64"), { width, height } = size;
		return {
			data: encoded,
			mimeType: "image/jpeg",
			width,
			height,
			tabId: tab.id,
			viewport,
			coordinateSpace: "css" as const,
		};
	}
	private emit(event: BrowserEvent) {
		for (const listener of [...this.listeners]) {
			try {
				listener(event);
			} catch {
				this.listeners.delete(listener);
			}
		}
	}
	private stopFrames() {
		clearTimeout(this.timer);
		this.timer = undefined;
	}
	private async frame() {
		if (this.closed || !this.listeners.size || this.capturing) return;
		this.capturing = true;
		try {
			this.emit({ type: "frame", ...(await this.capture()) });
		} catch {
			if (!this.browser.isConnected()) this.emit({ type: "closed" });
		} finally {
			this.capturing = false;
			if (!this.closed && this.listeners.size)
				this.timer = setTimeout(() => {
					void this.frame();
				}, 250);
		}
	}
	async subscribe(listener: (event: BrowserEvent) => void) {
		this.listeners.add(listener);
		if (this.listeners.size === 1) void this.frame();
		return () => {
			this.listeners.delete(listener);
			if (!this.listeners.size) this.stopFrames();
		};
	}
	private disconnectTests() {
		for (const socket of this.automation.connections) socket.destroy();
		this.automation.connections.clear();
	}
	private watchDialogs(page: Page) {
		if (this.dialogHandlers.has(page)) return;
		const handler = (dialog: Dialog) =>
			this.dialogs.set(page, { id: randomUUID(), dialog });
		this.dialogHandlers.set(page, handler);
		page.on("dialog", handler);
	}
	setManualControl(active: boolean) {
		this.manual = active;
		if (active) {
			for (const page of this.tabs.keys()) this.watchDialogs(page);
		} else {
			for (const [page, handler] of this.dialogHandlers)
				page.off("dialog", handler);
			this.dialogHandlers.clear();
			for (const { dialog } of this.dialogs.values())
				void dialog.dismiss().catch(() => {});
			this.dialogs.clear();
		}
	}
	async cancelInput() {
		this.disconnectTests();
		if (this.active.isClosed()) return;
		await Promise.allSettled(
			[...this.pressed].map((key) => this.active.keyboard.up(key)),
		);
		this.pressed.clear();
		await Promise.allSettled(
			["left", "middle", "right"].map((button) =>
				this.active.mouse.up({ button: button as "left" | "middle" | "right" }),
			),
		);
	}
	async execute(
		command: Command,
		guard: () => void = () => {},
		signal?: AbortSignal,
	): Promise<unknown> {
		try {
			return await this.perform(command, guard, signal);
		} catch (error) {
			if (error instanceof BrowserError) throw error;
			if (error instanceof Error && error.name === "TimeoutError")
				throw new BrowserError(
					`${command.command} timed out in ${this.automation.engine}. The page may still be loading; inspect it before retrying.`,
					504,
				);
			throw new BrowserError(
				`${command.command} failed in ${this.automation.engine}: ${error instanceof Error ? error.message.split("\n")[0] : "Browser unavailable"}`,
				502,
			);
		}
	}
	private async perform(
		command: Command,
		guard: () => void,
		signal?: AbortSignal,
	): Promise<unknown> {
		guard();
		if (signal?.aborted)
			throw new BrowserError("Browser request canceled", 499);
		if (command.command === "tabs") return this.state();
		if (command.command === "new-tab") {
			if (this.tabs.size >= 64)
				throw new BrowserError(
					"Browser session has reached its 64-tab limit",
					429,
				);
			if (!this.browser.contexts().includes(this.context))
				this.context = await this.browser.newContext(this.contextOptions);
			this.active = await this.context.newPage();
			return this.state();
		}
		const page = this.page();
		if (
			"tabId" in command &&
			command.tabId &&
			!["select-tab", "close-tab"].includes(command.command) &&
			command.tabId !== this.tabs.get(page)?.id
		)
			throw new BrowserError("Tab changed; refresh before sending input", 409);
		switch (command.command) {
			case "goto":
				await page.goto(command.url, { waitUntil: "commit", timeout: 15_000 });
				break;
			case "back":
				await page.goBack({ waitUntil: "commit", timeout: 15_000 });
				break;
			case "forward":
				await page.goForward({ waitUntil: "commit", timeout: 15_000 });
				break;
			case "reload":
				await page.reload({ waitUntil: "commit", timeout: 15_000 });
				break;
			case "select-tab":
			case "close-tab": {
				const target = [...this.tabs].find(
					([, tab]) => tab.id === command.tabId,
				)?.[0];
				if (!target) throw new BrowserError("Tab is closed", 404);
				if (command.command === "close-tab") await target.close();
				else this.active = target;
				break;
			}
			case "screenshot":
				return this.capture();
			case "viewport":
				return {
					...(page.viewportSize() ?? { width: 1280, height: 800 }),
					deviceScaleFactor: await page.evaluate(() => devicePixelRatio),
				};
			case "resize":
				if (
					command.deviceScaleFactor !== undefined &&
					command.deviceScaleFactor !== 1
				)
					throw new BrowserError(
						"Lab display uses CSS pixels; set device scale in the Playwright context",
						422,
					);
				await page.setViewportSize({
					width: command.width,
					height: command.height,
				});
				break;
			case "click":
			case "fill": {
				const element = await page
					.locator(command.selector)
					.elementHandle({ timeout: 5_000 });
				if (!element)
					throw new BrowserError("Element is no longer available", 409);
				try {
					if (command.command === "click")
						await element.click({ trial: true, timeout: 5_000 });
					else
						await element.waitForElementState("editable", { timeout: 5_000 });
					guard();
					if (signal?.aborted)
						throw new BrowserError("Browser request canceled", 499);
					if (command.command === "click")
						await element.click({ force: true, timeout: 1_000 });
					else if (command.command === "fill")
						await element.fill(command.text, { force: true, timeout: 1_000 });
				} finally {
					await element.dispose();
				}
				break;
			}
			case "wait":
				await page
					.locator(command.selector)
					.waitFor({ state: "visible", timeout: 5_000 });
				break;
			case "type":
				await page.keyboard.insertText(command.text);
				break;
			case "press":
				await page.keyboard.press(
					command.key.replaceAll(
						"ControlOrMeta",
						process.platform === "darwin" ? "Meta" : "Control",
					),
				);
				break;
			case "click-at":
				if (this.profile === "desktop") await page.mouse.click(command.x, command.y);
				else await this.tap(page, command.x, command.y);
				break;
			case "scroll":
				// Playwright does not support mouse wheels in mobile WebKit.
				if (this.profile === "iphone") {
					await page.evaluate(({x, y, deltaX, deltaY}) => {
						let element = document.elementFromPoint(x ?? innerWidth / 2, y ?? innerHeight / 2);
						while (element) {
							const style = getComputedStyle(element);
							const vertical = deltaY && /auto|scroll/.test(style.overflowY) && element.scrollHeight > element.clientHeight;
							const horizontal = deltaX && /auto|scroll/.test(style.overflowX) && element.scrollWidth > element.clientWidth;
							if (vertical || horizontal) { element.scrollBy({left:deltaX, top:deltaY, behavior:"instant"}); return; }
							element = element.parentElement;
						}
						window.scrollBy({left:deltaX, top:deltaY, behavior:"instant"});
					}, {x:command.x, y:command.y, deltaX:command.deltaX ?? 0, deltaY:command.deltaY});
					break;
				}
				if (command.x !== undefined && command.y !== undefined)
					await page.mouse.move(command.x, command.y);
				await page.mouse.wheel(command.deltaX ?? 0, command.deltaY);
				break;
			case "pointer": {
				if (this.profile !== "desktop" && command.button === "left") {
					if (command.type === "mouseReleased" && !command.cancel)
						await this.tap(page, command.x, command.y);
					break;
				}
				for (const [mask, key] of [
					[1, "Alt"],
					[2, "Control"],
					[4, "Meta"],
					[8, "Shift"],
				] as const) {
					const down = Boolean((command.modifiers ?? 0) & mask);
					if (down && !this.pressed.has(key)) {
						await page.keyboard.down(key);
						this.pressed.add(key);
					}
					if (!down && this.pressed.has(key)) {
						await page.keyboard.up(key);
						this.pressed.delete(key);
					}
				}
				await page.mouse.move(command.x, command.y);
				const button = command.button === "none" ? "left" : command.button;
				if (command.type === "mousePressed")
					await page.mouse.down({ button, clickCount: command.clickCount });
				if (command.type === "mouseReleased")
					await page.mouse.up({ button, clickCount: command.clickCount });
				break;
			}
			case "selection":
				return {
					text: await page.evaluate(
						() => window.getSelection()?.toString() ?? "",
					),
				};
			case "snapshot":
			case "accessibility-snapshot":
				return {
					snapshot: await page.locator("body").ariaSnapshot({ timeout: 5_000 }),
					url: page.url(),
					format: "aria",
					scope: "main-frame",
					truncated: false,
				};
			case "dialog": {
				const entry = this.dialogs.get(page);
				if (!entry || command.dialogId !== entry.id)
					throw new BrowserError("Website dialog changed", 409);
				if (command.accept) await entry.dialog.accept(command.text);
				else await entry.dialog.dismiss();
				this.dialogs.delete(page);
				break;
			}
			case "video-status":
				return { state: "stopped" };
			default:
				throw new BrowserError(
					`The browser lab does not support ${command.command}; use the remote Playwright connection`,
					422,
				);
		}
		guard();
		return this.state();
	}
	private async tap(page: Page, x: number, y: number) {
		// WebKit's tap protocol takes screen points; Chromium takes layout CSS pixels.
		const scale = this.automation.engine === "webkit" ? await page.evaluate(() => visualViewport?.scale ?? 1) : 1;
		await page.touchscreen.tap(x * scale, y * scale);
	}
	close(): Promise<void> {
		return (this.closing ??= (async () => {
			this.closed = true;
			this.stopFrames();
			this.disconnectTests();
			try {
				await this.browser.close();
				this.disposed();
			} catch (error) {
				this.closing = undefined;
				throw error;
			}
		})());
	}
}
