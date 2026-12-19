// Ctrl/Cmd+V into the Bot Screen, injected into the Webapp by nginx
// (screen.nix). noVNC preventDefaults every keydown, so the browser never
// fires `paste` and the Webapp's paste bridge (a `paste` listener on
// [data-remote-screen]) never runs. Keep the shortcut from noVNC so the
// browser fires `paste`, hand the text to the bridge, then press V on the
// screen with key events noVNC forwards. The bridge only accepts the paste
// while you hold control. Drop once the Webapp forwards the shortcut itself.
(() => {
  // The browser's own paste shortcut: Cmd+V on macOS, Ctrl+V elsewhere.
  const mac = /Mac|iPhone|iPad/.test(navigator.platform);
  let pending = null;

  document.addEventListener(
    "keydown",
    (event) => {
      if (
        !event.isTrusted ||
        event.code !== "KeyV" ||
        !(mac ? event.metaKey : event.ctrlKey) ||
        event.altKey ||
        !(event.target instanceof Element) ||
        !event.target.closest("[data-remote-screen]")
      ) {
        return;
      }
      event.stopPropagation();
      pending = event.target;
    },
    true,
  );

  document.addEventListener(
    "paste",
    (event) => {
      const canvas = pending;
      pending = null;
      const text = event.clipboardData?.getData("text");
      if (!canvas || !event.isTrusted || !text) {
        return;
      }
      // Blink may target `paste` at a selection outside the screen, so hand
      // it to the bridge on the canvas ourselves.
      event.preventDefault();
      event.stopPropagation();
      const clipboardData = new DataTransfer();
      clipboardData.setData("text/plain", text);
      const forwarded = new ClipboardEvent("paste", {
        clipboardData,
        bubbles: true,
        cancelable: true,
      });
      canvas.dispatchEvent(forwarded);
      // The bridge cancels the paste it forwarded; anything else (watching,
      // too large) is dropped there, so don't type a stray V either.
      if (!forwarded.defaultPrevented) {
        return;
      }
      const key = (type, key, code, location = 0) =>
        canvas.dispatchEvent(
          new KeyboardEvent(type, { key, code, location, bubbles: true, cancelable: true }),
        );
      // Ctrl is already held on the screen. macOS Cmd is not Ctrl there and
      // noVNC holds it as Alt, so let it go and send Ctrl+V instead.
      if (mac) {
        key("keyup", "Meta", "MetaLeft", 1);
        key("keyup", "Meta", "MetaRight", 2);
        key("keydown", "Control", "ControlLeft", 1);
      }
      key("keydown", "v", "KeyV");
      key("keyup", "v", "KeyV");
      if (mac) key("keyup", "Control", "ControlLeft", 1);
    },
    true,
  );
})();
