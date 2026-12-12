# The OpenAPI (Swagger 2.0) description PostgREST generates from the schema and
# its comments, pointed at the project's /rest/v1 with the keys a request
# carries. $host and $scheme are the project's.
.host = $host
| .schemes = [$scheme]
| .basePath = "/rest/v1"
# rls_auto_enable is Supabase's ensure_rls event trigger, not callable.
| del(.paths["/"], .paths["/rpc/rls_auto_enable"])
| .info.title = "Energy Access Explorer API"
| .info.description = "The REST API of the Energy Access Explorer database, served by PostgREST (https://postgrest.org/en/stable/references/api.html). Every request carries the project's publishable (anon) key as `apikey`; without a user it sees what the public sees. To act as a user, also send their access token as `Authorization: Bearer <token>`. Row-level security decides what each request can read and write."
| .securityDefinitions = {
    apikey: {type: "apiKey", in: "header", name: "apikey",
      description: "The project's publishable (anon) key."},
    user: {type: "apiKey", in: "header", name: "Authorization",
      description: "`Bearer <access token>` of a logged-in user."}
  }
| .security = [{apikey: []}, {apikey: [], user: []}]
