// Auto-execute logic to bypass iOS Safari limitations gracefully
(async () => {
    try {
        const [tab] = await chrome.tabs.query({ active: true, currentWindow: true });
        
        if (tab && tab.id) {
            await chrome.tabs.sendMessage(tab.id, { action: "toggle_axilo" });
        }
    } catch (err) {
        console.error("Axilo activation error:", err);
    }

    // Let the app know the extension is set up (it can't check on its own).
    // Capped so a slow reply never holds the popup open.
    try {
        await Promise.race([
            browser.runtime.sendNativeMessage("com.alpunsal.axilo", { type: "opened" }),
            new Promise((resolve) => setTimeout(resolve, 500))
        ]);
    } catch (err) {
        console.error("Axilo native message failed:", err);
    }
    
    // Immediately close the popup so it feels like a native click
    window.close();
})();
