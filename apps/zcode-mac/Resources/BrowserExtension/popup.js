const statusBadge = document.getElementById("statusBadge");
const portInput = document.getElementById("portInput");
const tokenInput = document.getElementById("tokenInput");
const shareBtn = document.getElementById("shareBtn");
const msg = document.getElementById("msg");

shareBtn.addEventListener("click", async () => {
  const port = portInput.value.trim();
  const token = tokenInput.value.trim();
  if (!port || !token) {
    msg.textContent = "Paste the port and session token shown in ZCode Native's Browser Door popover.";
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
