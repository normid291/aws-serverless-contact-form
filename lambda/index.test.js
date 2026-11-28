"use strict";

// Run with: node --test
//
// These tests use a fake SES client, so nothing is sent and no AWS call is
// made. They cover the paths a visitor can reach: bad JSON, missing fields,
// an invalid address, oversized input, the honeypot, a successful send and an
// SES failure.

const test = require("node:test");
const assert = require("node:assert/strict");

const { createHandler, buildEmail, singleLine } = require("./index.js");

const SENDER = "sender@example.com";
const RECIPIENT = "inbox@example.com";
const FIXED_TIME = new Date("2026-11-27T10:00:00Z");

function fakeSes(result = { MessageId: "test-message-id" }) {
  const calls = [];
  return {
    calls,
    sendEmail: async (params) => {
      calls.push(params);
      if (result instanceof Error) throw result;
      return result;
    },
  };
}

function makeHandler(ses) {
  return createHandler({ ses, sender: SENDER, recipient: RECIPIENT, now: () => FIXED_TIME });
}

function event(body) {
  return { body: typeof body === "string" ? body : JSON.stringify(body) };
}

test("returns 400 for an empty body", async () => {
  const ses = fakeSes();
  const res = await makeHandler(ses)({ body: null });
  assert.equal(res.statusCode, 400);
  assert.equal(JSON.parse(res.body).success, false);
  assert.equal(ses.calls.length, 0);
});

test("returns 400 for malformed JSON", async () => {
  const ses = fakeSes();
  const res = await makeHandler(ses)(event("{not json"));
  assert.equal(res.statusCode, 400);
  assert.match(JSON.parse(res.body).message, /valid JSON/);
  assert.equal(ses.calls.length, 0);
});

test("returns 400 and names the missing fields", async () => {
  const ses = fakeSes();
  const res = await makeHandler(ses)(event({}));
  const payload = JSON.parse(res.body);
  assert.equal(res.statusCode, 400);
  assert.deepEqual(payload.errors.sort(), ["email is required", "message is required", "name is required"]);
  assert.equal(ses.calls.length, 0);
});

test("returns 400 for an invalid email address", async () => {
  const ses = fakeSes();
  const res = await makeHandler(ses)(event({ name: "Ada", email: "not-an-address", message: "Hello" }));
  assert.equal(res.statusCode, 400);
  assert.deepEqual(JSON.parse(res.body).errors, ["email must be a valid address"]);
  assert.equal(ses.calls.length, 0);
});

test("returns 400 when the message is over the length cap", async () => {
  const ses = fakeSes();
  const res = await makeHandler(ses)(event({ name: "Ada", email: "ada@example.com", message: "x".repeat(5001) }));
  assert.equal(res.statusCode, 400);
  assert.match(JSON.parse(res.body).errors[0], /5000 characters/);
  assert.equal(ses.calls.length, 0);
});

test("accepts a valid submission and sends one email", async () => {
  const ses = fakeSes();
  const res = await makeHandler(ses)(event({ name: "Ada Lovelace", email: "ada@example.com", message: "First program." }));

  assert.equal(res.statusCode, 200);
  const payload = JSON.parse(res.body);
  assert.equal(payload.success, true);
  assert.equal(payload.messageId, "test-message-id");
  assert.equal(ses.calls.length, 1);

  const params = ses.calls[0];
  assert.equal(params.Source, SENDER);
  assert.deepEqual(params.Destination.ToAddresses, [RECIPIENT]);
  assert.deepEqual(params.ReplyToAddresses, ["ada@example.com"]);
  assert.equal(params.Message.Subject.Data, "Contact form: message from Ada Lovelace");
  assert.match(params.Message.Body.Text.Data, /First program\./);
  assert.match(params.Message.Body.Html.Data, /Ada Lovelace/);
});

test("strips line breaks out of the subject", async () => {
  const ses = fakeSes();
  const name = "Ada\r\nBcc: someone@example.com";
  await makeHandler(ses)(event({ name, email: "ada@example.com", message: "Hello" }));

  const subject = ses.calls[0].Message.Subject.Data;
  assert.equal(subject.includes("\n"), false);
  assert.equal(subject.includes("\r"), false);
  assert.equal(singleLine(name), "Ada Bcc: someone@example.com");
});

test("escapes HTML in the message body", async () => {
  const ses = fakeSes();
  await makeHandler(ses)(event({
    name: "<script>alert(1)</script>",
    email: "ada@example.com",
    message: "<img src=x onerror=alert(1)> & \"quotes\"",
  }));

  const html = ses.calls[0].Message.Body.Html.Data;
  assert.equal(html.includes("<script>alert(1)</script>"), false);
  assert.equal(html.includes("&lt;script&gt;"), true);
  assert.equal(html.includes("&lt;img src=x onerror=alert(1)&gt;"), true);
});

test("silently accepts a filled honeypot without sending", async () => {
  const ses = fakeSes();
  const res = await makeHandler(ses)(event({
    name: "Bot",
    email: "bot@example.com",
    message: "Buy things",
    company: "spam corp",
  }));

  assert.equal(res.statusCode, 200);
  assert.equal(JSON.parse(res.body).success, true);
  assert.equal(ses.calls.length, 0);
});

test("returns 502 when SES fails and leaks nothing", async () => {
  const error = new Error("Message rejected: Email address is not verified");
  error.name = "MessageRejected";
  const ses = fakeSes(error);
  const res = await makeHandler(ses)(event({ name: "Ada", email: "ada@example.com", message: "Hello" }));

  assert.equal(res.statusCode, 502);
  const payload = JSON.parse(res.body);
  assert.equal(payload.success, false);
  assert.equal(res.body.includes("not verified"), false);
  assert.equal(res.body.includes("MessageRejected"), false);
});

test("returns 500 when the function is missing its configuration", async () => {
  const ses = fakeSes();
  const handler = createHandler({ ses, sender: "", recipient: RECIPIENT });
  const res = await handler(event({ name: "Ada", email: "ada@example.com", message: "Hello" }));
  assert.equal(res.statusCode, 500);
  assert.equal(ses.calls.length, 0);
});

test("answers a CORS preflight without sending anything", async () => {
  const ses = fakeSes();
  const res = await makeHandler(ses)({ httpMethod: "OPTIONS" });
  assert.equal(res.statusCode, 204);
  assert.equal(res.headers["Access-Control-Allow-Origin"], "*");
  assert.equal(ses.calls.length, 0);
});

test("every response carries the CORS headers and JSON content type", async () => {
  const ses = fakeSes();
  const responses = [
    await makeHandler(ses)({ body: null }),
    await makeHandler(ses)(event({})),
    await makeHandler(ses)(event({ name: "Ada", email: "ada@example.com", message: "Hello" })),
  ];

  for (const res of responses) {
    assert.equal(res.headers["Access-Control-Allow-Origin"], "*");
    assert.equal(res.headers["Content-Type"], "application/json");
  }
});

test("buildEmail uses the supplied timestamp", () => {
  const params = buildEmail(
    { name: "Ada", email: "ada@example.com", message: "Hello" },
    { sender: SENDER, recipient: RECIPIENT, receivedAt: FIXED_TIME },
  );
  assert.match(params.Message.Body.Text.Data, /2026-11-27T10:00:00\.000Z/);
});
