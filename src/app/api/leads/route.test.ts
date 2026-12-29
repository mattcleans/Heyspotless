import { beforeEach, describe, expect, it, vi } from "vitest";
import { NextRequest } from "next/server";
import { PriceBookError } from "@/lib/pricing/quote";

const m = vi.hoisted(() => ({
  demo: false,
  admin: vi.fn(),
  rpc: vi.fn(),
  quote: vi.fn(),
  realBuildQuote: null as null | typeof import("@/lib/pricing/quote").buildQuote,
  messaging: vi.fn(() => false),
  send: vi.fn(),
  claim: vi.fn(),
}));

vi.mock("@/lib/supabase/env", () => ({ isDemoMode: () => m.demo }));
vi.mock("@/lib/supabase/admin", () => ({ createAdminClient: m.admin }));
vi.mock("@/lib/pricing/quote", async (importOriginal) => {
  const actual = await importOriginal<typeof import("@/lib/pricing/quote")>();
  m.realBuildQuote = actual.buildQuote;
  return { ...actual, buildQuote: m.quote };
});
vi.mock("@/lib/messaging/env", () => ({ isMessagingEnabled: m.messaging }));
vi.mock("@/lib/messaging/gateway", () => ({ sendSms: m.send }));
vi.mock("@/lib/messaging/store", () => ({
  LEAD_ACK: "lead_ack",
  MessagingStore: class {
    claimByKey = m.claim;
    settle = vi.fn();
  },
}));

import { POST } from "./route";

const body = {
  firstName: "Dana",
  phone: "2145550143",
  address: "9 Reply Road, Plano TX",
  service: "standard",
  frequency: "biweekly",
  rooms: { bedrooms: 2, bathrooms: 2 },
  smsConsent: true,
};

function post(payload: unknown = body) {
  return POST(
    new NextRequest("https://example.test/api/leads", {
      method: "POST",
      body: JSON.stringify(payload),
    }),
  );
}

beforeEach(() => {
  vi.clearAllMocks();
  m.demo = false;
  m.messaging.mockReturnValue(false);
  m.admin.mockReturnValue({ rpc: m.rpc });
  m.rpc.mockResolvedValue({ data: "lead-1", error: null });
  m.quote.mockImplementation(m.realBuildQuote!);
});

describe("POST /api/leads quoted-price guard", () => {
  it("refuses a null quote and writes nothing", async () => {
    m.quote.mockReturnValue(null);
    const response = await post();
    expect(response.status).toBe(400);
    expect(await response.json()).toEqual({
      error: "a quoted price greater than zero is required",
    });
    expect(m.admin).not.toHaveBeenCalled();
    expect(m.rpc).not.toHaveBeenCalled();
    expect(m.send).not.toHaveBeenCalled();
    expect(m.claim).not.toHaveBeenCalled();
  });

  it("refuses a 0 quote and writes nothing", async () => {
    m.quote.mockReturnValue({ totalCents: 0, estimatedMinutes: 120 });
    const response = await post();
    expect(response.status).toBe(400);
    expect(await response.json()).toEqual({
      error: "a quoted price greater than zero is required",
    });
    expect(m.admin).not.toHaveBeenCalled();
    expect(m.rpc).not.toHaveBeenCalled();
    expect(m.send).not.toHaveBeenCalled();
  });

  it("refuses a buildQuote throw and writes nothing", async () => {
    m.quote.mockImplementation(() => {
      throw new PriceBookError("deep is not sold at frequency \"weekly\"");
    });
    const response = await post({ ...body, service: "deep", frequency: "weekly" });
    expect(response.status).toBe(400);
    expect((await response.json()).error).toMatch(/not sold|quoted price/i);
    expect(m.admin).not.toHaveBeenCalled();
    expect(m.rpc).not.toHaveBeenCalled();
    expect(m.send).not.toHaveBeenCalled();
  });

  it("saves a valid quote", async () => {
    const expected = m.realBuildQuote!("standard", "biweekly", {
      bedrooms: 2,
      bathrooms: 2,
      halfBaths: 0,
      kitchens: 1,
      livingRooms: 1,
      utilityRooms: 1,
    });
    const response = await post();
    expect(response.status).toBe(200);
    expect(await response.json()).toEqual({ received: true });
    expect(m.rpc).toHaveBeenCalledWith(
      "record_lead",
      expect.objectContaining({
        p_quoted_price_cents: expected.totalCents,
        p_estimated_minutes: expected.estimatedMinutes,
      }),
    );
    expect(expected.totalCents).toBeGreaterThan(0);
  });
});
