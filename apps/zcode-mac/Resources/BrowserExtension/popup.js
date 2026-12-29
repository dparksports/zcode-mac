const statusBadge = document.getElementById("statusBadge");
const pairingInput = document.getElementById("pairingInput");
const shareBtn = document.getElementById("shareBtn");
const msg = document.getElementById("msg");

shareBtn.addEventListener("click", async () => {
  const raw = pairingInput.value.trim();
  const sep = raw.indexOf(":");
  if (sep <= 0) {
    msg.textContent = "Paste the Pairing Code (port:token) shown in ZCode Native's Browser Door popover.";
    return;
  }
  const port = raw.slice(0, sep).trim();
  const token = raw.slice(sep + 1).trim();
  if (!port || !token) {
    msg.textContent = "Invalid pairing code. Copy a fresh one from ZCode Native.";
    return;
  }

  shareBtn.disabled = true;
  msg.textContent = "Reading this tab only…";
  try {
    const [tab] = await chrome.tabs.query({ active: true, currentWindow: true });
    if (!tab || !tab.id) throw new Error("No active tab found.");
    const [{ result }] = await chrome.scripting.executeScript({
      target: { tabId: tab.id },
      func: () => document.body ? document.body.innerText : "",
    });
    const res = await fetch(`http://127.0.0.1:${port}/tab`, {
      method: "POST",
      headers: {
        "Content-Type": "application/json",
        "Authorization": `Bearer ${token}`,
      },
      body: JSON.stringify({
        url: tab.url || "",
        title: tab.title || "",
        text: (result || "").slice(0, 32000),
      }),
    });
    if (!res.ok) throw new Error(`Bridge rejected request (HTTP ${res.status}). Is the door still open?`);
    statusBadge.textContent = "Shared ✓";
    statusBadge.className = "status open";
    msg.textContent = "Sent to ZCode Native. Access ends as soon as you leave or close this tab.";
  } catch (err) {
    msg.textContent = err.message || String(err);
  } finally {
    shareBtn.disabled = false;
  }
});
