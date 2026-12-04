// Cognito Pre Token Generation (V2_0): puts the user's permissions from the identity service into
// the tokens, in the shape the services already read from Keycloak:
//   scope             "READ-USER ADD-USER ..."  (Spring reads it as SCOPE_READ-USER)
//   permission_groups "SUPER-ADMINISTRATOR ..."
//   user_id           identity's public user id (e.g. IK101KO)
// identity is reached privately (Cloud Map, inside the VPC) with a service-communication-id that
// holds READ-USER there. Cognito gives a trigger 5 seconds, so the call times out after 3.5 s.

const IDENTITY_URL = process.env.IDENTITY_URL; // http://identity.factory.local:50001/identity/
const CALLER_ID = process.env.CALLER_ID;       // service-communication-id, e.g. Profile.Identity
const REQUIRE_USER = process.env.REQUIRE_IDENTITY_USER === "true";
const TIMEOUT_MS = Number(process.env.TIMEOUT_MS || 3500);

async function findUser(email) {
  const url = new URL("v1/users", IDENTITY_URL);
  url.searchParams.set("email", email);
  url.searchParams.set("expand", "groups");
  url.searchParams.set("status", "1");

  const res = await fetch(url, {
    headers: {
      "service-communication-id": CALLER_ID,
      "correlation-id": `cognito-${crypto.randomUUID()}`,
      accept: "application/json",
    },
    signal: AbortSignal.timeout(TIMEOUT_MS),
  });
  if (res.status === 204 || res.status === 404) return null;
  if (!res.ok) throw new Error(`identity answered ${res.status}`);
  const body = await res.json();
  return body?.data?.[0] ?? null;
}

export const handler = async (event) => {
  const attrs = event.request?.userAttributes ?? {};
  const email = (attrs.email || "").trim().toLowerCase();

  let user = null;
  if (email) {
    try {
      user = await findUser(email);
    } catch (err) {
      console.error(JSON.stringify({ msg: "identity lookup failed", trigger: event.triggerSource, error: String(err) }));
      if (REQUIRE_USER) throw new Error("Permissions are unavailable, try again later");
    }
  }

  if (!user) {
    console.warn(JSON.stringify({ msg: "user not in identity", trigger: event.triggerSource }));
    if (REQUIRE_USER) throw new Error("User is not registered");
    return event;
  }

  const groups = (user.permissionGroups ?? []).map((g) => g.id);
  const permissions = [
    ...new Set((user.permissionGroups ?? []).flatMap((g) => (g.permissions ?? []).map((p) => p.id))),
  ].sort();

  const claims = {
    user_id: user.id,
    permission_groups: groups.join(" "),
    given_name: user.firstName ?? attrs.given_name ?? "",
    family_name: user.lastName ?? attrs.family_name ?? "",
  };

  event.response = {
    claimsAndScopeOverrideDetails: {
      idTokenGeneration: {
        claimsToAddOrOverride: { ...claims, scope: permissions.join(" ") },
      },
      accessTokenGeneration: {
        claimsToAddOrOverride: { ...claims, email },
        scopesToAdd: permissions,
      },
    },
  };

  console.log(JSON.stringify({ msg: "token enriched", user_id: user.id, groups, permissions: permissions.length }));
  return event;
};
