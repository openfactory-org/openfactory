import { render, screen } from "@testing-library/react";
import { MemoryRouter } from "react-router-dom";
import { describe, expect, it } from "vitest";
import type { Run, WorkItem } from "../api/client";
import { PageHeader } from "../components/ui";
import { RunTable } from "../pages/Runs";
import { WorkTable } from "../pages/Work";

const LONG_WORK_TITLE = "Investigate the intermittent login redirect loop on staging and add regression coverage";
const LONG_RUN_TITLE = "Fix the login redirect loop and add regression coverage for the staging environment";
const runBase = { factory_id: "fac_1", created_at: "2026-01-01T00:00:00Z", source: "DASHBOARD" } as const;

describe("full-title tooltips", () => {
  it("puts the full work-item title on the row link", () => {
    const wi: WorkItem = { id: "wi_1", factory_id: "fac_1", title: LONG_WORK_TITLE, stage: "building" };
    render(
      <MemoryRouter>
        <WorkTable fid="fac_1" items={[wi]} />
      </MemoryRouter>,
    );
    expect(screen.getByRole("link", { name: LONG_WORK_TITLE })).toHaveAttribute("title", LONG_WORK_TITLE);
  });

  it("puts the full run title on the row link", () => {
    const run: Run = { ...runBase, run_id: "run_1", state: "RUNNING", title: LONG_RUN_TITLE };
    render(
      <MemoryRouter>
        <RunTable runs={[run]} />
      </MemoryRouter>,
    );
    expect(screen.getByRole("link", { name: LONG_RUN_TITLE })).toHaveAttribute("title", LONG_RUN_TITLE);
  });

  it("puts the full work-item title on the detail header", () => {
    render(
      <MemoryRouter>
        <PageHeader display title={LONG_WORK_TITLE} titleTooltip={LONG_WORK_TITLE} />
      </MemoryRouter>,
    );
    expect(screen.getByRole("heading", { level: 1, name: LONG_WORK_TITLE })).toHaveAttribute("title", LONG_WORK_TITLE);
  });

  it("does not add a tooltip for an ID fallback", () => {
    const wi: WorkItem = { id: "wi_1", factory_id: "fac_1", title: "", stage: "building" };
    const run: Run = { ...runBase, run_id: "run_1", state: "RUNNING" };
    const { container } = render(
      <MemoryRouter>
        <WorkTable fid="fac_1" items={[wi]} />
        <RunTable runs={[run]} />
      </MemoryRouter>,
    );
    const links = container.querySelectorAll("a.row-title");
    expect(links).toHaveLength(2);
    links.forEach((link) => expect(link).not.toHaveAttribute("title"));
  });
});
