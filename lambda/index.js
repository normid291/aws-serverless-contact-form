"use strict";

// Contact form handler.
//
// Receives a JSON body from API Gateway, validates it and sends one email
// through SES. Everything the visitor typed is treated as untrusted: it is
// length capped, stripped of line breaks before it reaches a mail header, and
// HTML escaped before it reaches the HTML body.
//
// The SES client is injected so the handler can be tested with a fake and so
// no module level side effects run at import time.

const LIMITS = { name: 100, email: 254, message: 5000 };
const EMAIL_PATTERN = /^[^\s@]+@[^\s@]+\.[^\s@]+$/;

const CORS_HEADERS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "Content-Type",
  "Access-Control-Allow-Methods": "POST,OPTIONS",
};

function escapeHtml(value) {
  return String(value)
    .replace(/&/g, "&amp;")
    .replace(/</g, "&lt;")
    .replace(/>/g, "&gt;")
    .replace(/"/g, "&quot;")
    .replace(/'/g, "&#x27;");
}

// Headers must not contain a line break. A name like "Bob\nBcc: ..." is the
// classic header injection attempt, so collapse everything to one line.
function singleLine(value) {
  return String(value).replace(/[\r\n]+/g, " ").trim();
}

function response(statusCode, payload) {
  return {
    statusCode,
    headers: { ...CORS_HEADERS, "Content-Type": "application/json" },
    body: JSON.stringify(payload),
  };
}

function readBody(event) {
  if (!event || typeof event.body !== "string" || event.body.trim() === "") {
    return { error: "Request body is required." };
  }

  let raw = event.body;
  if (event.isBase64Encoded) {
    raw = Buffer.from(raw, "base64").toString("utf8");
  }

  try {
    const parsed = JSON.parse(raw);
    if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) {
      return { error: "Request body must be a JSON object." };
    }
    return { value: parsed };
  } catch {
    return { error: "Request body must be valid JSON." };
  }
}

function validate(input) {
  const errors = [];
  const text = (value) => (typeof value === "string" ? value.trim() : "");

  const values = {
    name: text(input.name),
    email: text(input.email),
    message: text(input.message),
    // Hidden field that a person never sees and a naive bot fills in.
    honeypot: text(input.company),
  };

  if (!values.name) errors.push("name is required");
  if (values.name.length > LIMITS.name) errors.push(`name must be ${LIMITS.name} characters or fewer`);

  if (!values.email) {
    errors.push("email is required");
  } else if (values.email.length > LIMITS.email) {
    errors.push(`email must be ${LIMITS.email} characters or fewer`);
  } else if (!EMAIL_PATTERN.test(values.email)) {
    errors.push("email must be a valid address");
  }

  if (!values.message) errors.push("message is required");
  if (values.message.length > LIMITS.message) errors.push(`message must be ${LIMITS.message} characters or fewer`);

  return { values, errors };
}

function buildEmail(values, { sender, recipient, receivedAt }) {
  const safeName = singleLine(values.name).slice(0, LIMITS.name);
  const safeEmail = singleLine(values.email).slice(0, LIMITS.email);
  const received = (receivedAt || new Date()).toISOString();

  const textBody = [
    `Name: ${values.name}`,
    `Email: ${safeEmail}`,
    `Received: ${received}`,
    "",
    "Message:",
    values.message,
  ].join("\n");

  const htmlBody = `<!DOCTYPE html>
<html lang="en">
<head><meta charset="utf-8" /><title>New contact form message</title></head>
<body style="margin:0;padding:24px;background:#f4f6fb;font-family:system-ui,-apple-system,Segoe UI,Roboto,sans-serif;color:#1b2333;">
  <div style="max-width:600px;margin:0 auto;background:#ffffff;border-radius:12px;overflow:hidden;border:1px solid #e3e8f1;">
    <div style="background:#1f3a8a;color:#ffffff;padding:20px 24px;">
      <h1 style="margin:0;font-size:18px;font-weight:600;">New contact form message</h1>
    </div>
    <div style="padding:24px;">
      <p style="margin:0 0 8px;"><strong>Name:</strong> ${escapeHtml(values.name)}</p>
      <p style="margin:0 0 8px;"><strong>Email:</strong> <a href="mailto:${escapeHtml(safeEmail)}" style="color:#1f3a8a;">${escapeHtml(safeEmail)}</a></p>
      <p style="margin:0 0 20px;"><strong>Received:</strong> ${escapeHtml(received)}</p>
      <div style="border-left:4px solid #1f3a8a;background:#f8fafd;padding:16px;">
        <p style="margin:0 0 6px;font-weight:600;">Message</p>
        <p style="margin:0;white-space:pre-wrap;">${escapeHtml(values.message)}</p>
      </div>
      <p style="margin:24px 0 0;color:#6b7891;font-size:12px;">Sent by the serverless contact form on AWS Lambda and SES. Reply to this email to answer the visitor directly.</p>
    </div>
  </div>
</body>
</html>`;

  return {
    Source: sender,
    Destination: { ToAddresses: [recipient] },
    ReplyToAddresses: [safeEmail],
    Message: {
      Subject: { Data: `Contact form: message from ${safeName}`, Charset: "UTF-8" },
      Body: {
        Text: { Data: textBody, Charset: "UTF-8" },
        Html: { Data: htmlBody, Charset: "UTF-8" },
      },
    },
  };
}

function createHandler({ ses, sender, recipient, now } = {}) {
  return async function handler(event) {
    const method = event && (event.httpMethod || (event.requestContext && event.requestContext.http && event.requestContext.http.method));
    if (method === "OPTIONS") {
      return { statusCode: 204, headers: CORS_HEADERS, body: "" };
    }

    if (!sender || !recipient) {
      console.error("configuration error: SES_SENDER and SES_RECIPIENT must both be set");
      return response(500, { success: false, message: "The form is not configured correctly." });
    }

    const body = readBody(event);
    if (body.error) {
      return response(400, { success: false, message: body.error });
    }

    const { values, errors } = validate(body.value);

    // A filled honeypot gets a success response and no email, so a bot learns
    // nothing and the inbox stays quiet.
    if (values.honeypot) {
      console.log("ignored submission: honeypot field was filled");
      return response(200, { success: true, message: "Message received." });
    }

    if (errors.length > 0) {
      return response(400, {
        success: false,
        message: "Please check the form and try again.",
        errors,
      });
    }

    const params = buildEmail(values, { sender, recipient, receivedAt: now ? now() : new Date() });

    try {
      const result = await ses.sendEmail(params);
      // The SDK v3 returns MessageId, not messageId.
      const messageId = result && (result.MessageId || result.messageId);
      // Log only metadata. The name, address and message are personal data and
      // do not belong in CloudWatch Logs.
      console.log("message sent", { messageId, messageLength: values.message.length });
      return response(200, {
        success: true,
        message: "Message received. Thank you.",
        messageId,
      });
    } catch (error) {
      // Log the failure class, never the payload.
      console.error("send failed", {
        name: error && error.name,
        status: error && error.$metadata && error.$metadata.httpStatusCode,
      });
      return response(502, {
        success: false,
        message: "The message could not be sent. Please try again later.",
      });
    }
  };
}

function defaultSes() {
  // Loaded lazily so tests can inject a fake without the SDK installed.
  const { SESClient, SendEmailCommand } = require("@aws-sdk/client-ses");
  const client = new SESClient({ region: process.env.AWS_REGION });
  return {
    sendEmail: (params) => client.send(new SendEmailCommand(params)),
  };
}

let cached;

function handler(event, context) {
  if (!cached) {
    cached = createHandler({
      ses: defaultSes(),
      sender: process.env.SES_SENDER,
      recipient: process.env.SES_RECIPIENT,
    });
  }
  return cached(event, context);
}

module.exports = {
  handler,
  createHandler,
  readBody,
  validate,
  buildEmail,
  escapeHtml,
  singleLine,
  LIMITS,
};
