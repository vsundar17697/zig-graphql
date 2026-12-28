# Operator access

The [console](../../console/README.md) signs people in at your provider. The admin
secret does everything. Give others only what they need on the
management listener:

| Scope | Allows |
|---|---|
| `metrics` | `GET /metrics` |
| `read` | `GET /revision`, `/inconsistencies`, `/operations`, `/openapi`, `/events`, `/audit`, `/schema`, `/capabilities` |
| `operate` | redelivering, invoking and pruning events |
| `deploy` | `POST /revision`, `/revision/check` |

A person sends a token from your identity provider, checked against
`PG_GQL_OPERATOR_JWT_ISSUER`, `PG_GQL_OPERATOR_JWT_AUDIENCE` and
`PG_GQL_OPERATOR_JWKS_URL` (or `PG_GQL_OPERATOR_JWT_HS256_KEY`; with neither, the
issuer's own keys are discovered), with scopes such
as `"scope": "pggql:read pggql:operate"`. A provider that cannot sign scopes, such
as Dex over a directory, lists groups instead: `PG_GQL_OPERATOR_GROUP_SCOPES`
(`readers=read,ops=operate,ops=deploy`) says what each group grants, from the
claim `PG_GQL_OPERATOR_GROUPS_CLAIM` (`groups`). A person is named in the audit by
`sub`, or by `PG_GQL_OPERATOR_NAME_CLAIM` (`email`) where the subject is opaque.
A service sends its own token, listed
by hash in `PG_GQL_OPERATORS_PATH`:

```json
{"operators": [{"name": "prometheus", "token_sha256": "<hex>",
                "scopes": ["metrics"], "expires_at": 1830000000}]}
```

Both are `Authorization: Bearer`. Every change is written to
`pggql_control.admin_audit` before it is made, and refused if it cannot be: the
server's database role needs `SELECT, INSERT, UPDATE` on that table
([0027](../decisions/0027-operators-have-scopes-and-changes-a-record.md)).
