import type { Metadata } from "next";
import type { ReactNode } from "react";
import { ToolsOffline } from "@/components/tools/offline";
import "./tools.css";

// The tools have their own web manifest, so "Add to home screen" opens /tools. The rest of the site keeps site.webmanifest.
export const metadata: Metadata = { manifest: "/tools.webmanifest" };

/** The training tools share one stylesheet and work offline after one visit; each page renders its own header, main and footer. */
export default function ToolsLayout({ children }: { children: ReactNode }) {
  return (
    <>
      {children}
      <ToolsOffline />
    </>
  );
}
