"use client";

import { useEffect } from "react";

/** Lets the tools work offline after one visit: registers public/tools-sw.js, scoped to /tools. Production builds only. */
export function ToolsOffline() {
  useEffect(() => {
    if (import.meta.env.DEV || !("serviceWorker" in navigator)) return;
    navigator.serviceWorker.register("/tools-sw.js", { scope: "/tools" }).catch(() => { /* offline support is optional */ });
  }, []);
  return null;
}
