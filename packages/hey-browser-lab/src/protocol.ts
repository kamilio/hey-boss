export class BrowserError extends Error { constructor(message: string, readonly status = 400) { super(message); } }
export interface Viewport { width: number; height: number; deviceScaleFactor?: number }
export type Command =
	| { command: "goto"; url: string }
	| {
			command: "webfetch";
			url: string;
			maxChars: number;
			offset: number;
			find: string;
	  }
	| { command: "snapshot" | "screenshot" | "back" | "forward" | "reload" }
	| { command: "accessibility-snapshot" }
	| { command: "video-start" | "video-status" }
	| { command: "video-stop"; recordingId?: string }
	| { command: "click" | "wait"; selector: string }
	| { command: "fill"; selector: string; text: string }
	| { command: "type"; text: string }
	| { command: "press"; key: string }
	| { command: "viewport" }
	| { command: "selection"; tabId?: string }
	| ({ command: "resize" } & Viewport)
	| { command: "tabs" | "new-tab" }
	| { command: "select-tab" | "close-tab"; tabId: string }
	| {
			command: "select-option";
			tabId: string;
			pickerId: string;
			index: number | null;
	  }
	| {
			command: "dialog";
			accept: boolean;
			text: string;
			dialogId?: string;
			tabId?: string;
	  }
	| {
			command: "touch";
			type: TouchPhase;
			tabId?: string;
			touchPoints: Array<{ x: number; y: number; id: number }>;
	  }
	| {
			command: "pointer";
			tabId?: string;
			type: "mouseMoved" | "mousePressed" | "mouseReleased";
			x: number;
			y: number;
			button: "left" | "right" | "middle" | "none";
			buttons: number;
			clickCount: number;
			modifiers?: number;
			cancel?: boolean;
	  }
	| { command: "click-at"; x: number; y: number }
	| {
			command: "scroll";
			deltaY: number;
			deltaX?: number;
			x?: number;
			y?: number;
			modifiers?: number;
			tabId?: string;
	  };


export type BrowserEvent = {type: "frame"; data: string; mimeType: string; width: number; height: number; tabId?: string; viewport?: Viewport; coordinateSpace?: "css"} | {type: "closed"};
export interface BrowserPage {
 automation?: {engine: string; version: string; playwrightVersion: string; socketPath: string; connections: Set<import("node:net").Socket>};
 execute(command: Command, guard?: () => void, signal?: AbortSignal): Promise<unknown>;
 close(): Promise<void>;
}
export interface BrowserBackend {
 open(options?: {passkeys?: boolean; engine?: "chromium" | "firefox" | "webkit" | "chrome"; profile?: "desktop" | "iphone" | "android"}): Promise<BrowserPage>;
 close(): Promise<void>;
}
