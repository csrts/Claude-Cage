import { setMessages, translate } from "../message-catalog.mjs";
import { localizeBackendMessage } from "../backend-message.mjs";

const localeSuffix = typeof location !== "undefined" && location.pathname === "/" &&
  navigator.userAgent.match(/ CageMobile\/1 CageLocale\/(ru|en)$/)?.[1];

export const mobileLocale = localeSuffix || "zh-CN";

if (mobileLocale === "ru") {
  const [{ default: desktopRussian }, { default: mobileRussian }] = await Promise.all([
    import("../locales/ru.json", { with: { type: "json" } }),
    import("./ru.json", { with: { type: "json" } }),
  ]);
  setMessages({ ...desktopRussian, ...mobileRussian });
} else if (mobileLocale === "en") {
  const [{ default: sharedEnglish }, { default: mobileEnglish }] = await Promise.all([
    import("./en-shared.json", { with: { type: "json" } }),
    import("./en.json", { with: { type: "json" } }),
  ]);
  setMessages({ ...sharedEnglish, ...mobileEnglish });
}
if (localeSuffix) document.documentElement.lang = mobileLocale;

export const mobileText = translate;

export function mobileBackendText(message) {
  return localeSuffix ? localizeBackendMessage(message, mobileText) : message;
}
