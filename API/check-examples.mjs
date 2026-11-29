//
//  check-examples.mjs
//  RowFrame
//
//  Copyright (c) 2026 Jerry Hale.
//
//  This file is part of RowFrame and is licensed under the GNU Affero
//  General Public License, version 3 only. See LICENSE for the full text.
//
//  SPDX-License-Identifier: AGPL-3.0-only
//

import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import Ajv2020 from "ajv/dist/2020.js";
import addFormats from "ajv-formats";
import { parse } from "yaml";

const specURL = new URL("../Service/Sources/RowFrameService/Resources/openapi.yaml", import.meta.url);
const spec = parse(await readFile(specURL, "utf8"));
const ajv = new Ajv2020({ allErrors: true, strict: true });
addFormats(ajv);
ajv.addKeyword("components");

let checked = 0;

function resolveReference(entry) {
  if (!entry.$ref) return entry;

  const reference = entry.$ref;
  assert.ok(reference.startsWith("#/"), `Expected a local OpenAPI reference, got ${reference}`);
  const target = reference.slice(2).split("/").reduce(
    (parent, key) => parent?.[key.replaceAll("~1", "/").replaceAll("~0", "~")],
    spec,
  );
  assert.ok(target, `Unresolved OpenAPI reference ${reference}`);
  return target;
}

function checkSample(schema, value, label) {
  const validate = ajv.compile({ ...schema, components: { schemas: spec.components.schemas } });
  assert.ok(validate(value), `${label}: ${ajv.errorsText(validate.errors)}`);
  checked++;
}

function checkBody(message, label) {
  const media = resolveReference(message).content?.["application/json"];
  if (!media) return;

  assert.ok(media.schema, `${label} has no JSON schema`);
  if (Object.hasOwn(media, "example")) {
    checkSample(media.schema, media.example, label);
    return;
  }

  const examples = Object.entries(media.examples ?? {});
  assert.ok(examples.length, `${label} has no JSON example`);
  for (const [name, entry] of examples) {
    const example = resolveReference(entry);
    assert.ok(Object.hasOwn(example, "value"), `${label} example ${name} has no value`);
    checkSample(media.schema, example.value, `${label} example ${name}`);
  }
}

for (const pathItem of Object.values(spec.paths)) {
  for (const operation of Object.values(pathItem).filter((entry) => entry.operationId)) {
    const { operationId, requestBody, responses } = operation;
    for (const entry of [...(pathItem.parameters ?? []), ...(operation.parameters ?? [])]) {
      const parameter = resolveReference(entry);
      if (Object.hasOwn(parameter, "example")) {
        checkSample(parameter.schema, parameter.example, `${operationId} ${parameter.name} parameter`);
      }
    }

    if (requestBody) checkBody(requestBody, `${operationId} request`);
    for (const [status, response] of Object.entries(responses)) {
      checkBody(response, `${operationId} ${status} response`);
    }
  }
}

assert.ok(checked > 0, "No API examples were validated");
console.log(`Validated ${checked} API examples`);
