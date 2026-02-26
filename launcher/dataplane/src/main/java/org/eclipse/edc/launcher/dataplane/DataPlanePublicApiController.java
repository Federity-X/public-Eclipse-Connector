/*
 *  JAX-RS controller that serves data on the data-plane "public" web context.
 *  Consumers use the EDR bearer token to authenticate and pull data from here.
 */

package org.eclipse.edc.launcher.dataplane;

import jakarta.ws.rs.Consumes;
import jakarta.ws.rs.DELETE;
import jakarta.ws.rs.GET;
import jakarta.ws.rs.PATCH;
import jakarta.ws.rs.POST;
import jakarta.ws.rs.PUT;
import jakarta.ws.rs.Path;
import jakarta.ws.rs.Produces;
import jakarta.ws.rs.container.ContainerRequestContext;
import jakarta.ws.rs.core.Context;
import jakarta.ws.rs.core.HttpHeaders;
import jakarta.ws.rs.core.Response;
import okhttp3.OkHttpClient;
import okhttp3.Request;
import org.eclipse.edc.connector.dataplane.spi.iam.DataPlaneAuthorizationService;
import org.eclipse.edc.spi.monitor.Monitor;
import org.eclipse.edc.spi.types.domain.DataAddress;

import java.io.IOException;
import java.io.InputStream;
import java.util.HashMap;
import java.util.Map;
import java.util.Set;
import java.util.stream.Collectors;

import okio.BufferedSink;
import okio.Okio;

import static jakarta.ws.rs.core.MediaType.WILDCARD;
import static jakarta.ws.rs.core.Response.Status.BAD_GATEWAY;
import static jakarta.ws.rs.core.Response.Status.FORBIDDEN;
import static jakarta.ws.rs.core.Response.Status.UNAUTHORIZED;
import static org.eclipse.edc.spi.constants.CoreConstants.EDC_NAMESPACE;

/**
 * Public API controller for the data plane. Validates EDR tokens and proxies
 * requests to the actual data source described by the resolved
 * {@link DataAddress}.
 */
@Path("{any:.*}")
@Consumes(WILDCARD)
@Produces(WILDCARD)
public class DataPlanePublicApiController {

    private static final String BEARER_PREFIX = "Bearer ";

    /**
     * Property keys (or key substrings) whose values must never appear in logs
     * because they may contain credentials, tokens, or other secrets.
     */
    private static final Set<String> SENSITIVE_KEYS = Set.of(
            "authkey", "authcode", "secret", "password", "token", "header:");

    private final DataPlaneAuthorizationService authorizationService;
    private final OkHttpClient httpClient;
    private final Monitor monitor;

    public DataPlanePublicApiController(DataPlaneAuthorizationService authorizationService,
            OkHttpClient httpClient,
            Monitor monitor) {
        this.authorizationService = authorizationService;
        this.httpClient = httpClient;
        this.monitor = monitor;
    }

    @GET
    public Response get(@Context ContainerRequestContext requestContext) {
        return proxy(requestContext, "GET");
    }

    @POST
    public Response post(@Context ContainerRequestContext requestContext) {
        return proxy(requestContext, "POST");
    }

    @PUT
    public Response put(@Context ContainerRequestContext requestContext) {
        return proxy(requestContext, "PUT");
    }

    @PATCH
    public Response patch(@Context ContainerRequestContext requestContext) {
        return proxy(requestContext, "PATCH");
    }

    @DELETE
    public Response delete(@Context ContainerRequestContext requestContext) {
        return proxy(requestContext, "DELETE");
    }

    private Response proxy(ContainerRequestContext requestContext, String method) {
        // 1. Extract and validate the EDR bearer token
        var authHeader = requestContext.getHeaderString(HttpHeaders.AUTHORIZATION);
        if (authHeader == null || authHeader.isBlank()) {
            return Response.status(UNAUTHORIZED).entity("Missing Authorization header; expected 'Bearer <EDR-token>'")
                    .build();
        }
        if (!authHeader.startsWith(BEARER_PREFIX)) {
            return Response.status(UNAUTHORIZED).entity("Authorization header must use Bearer scheme").build();
        }
        var token = authHeader.substring(BEARER_PREFIX.length()).trim();
        if (token.isEmpty()) {
            return Response.status(UNAUTHORIZED).entity("Bearer token is empty").build();
        }

        // Build request properties map for access control
        var requestPath = requestContext.getUriInfo().getPath();
        var requestData = buildRequestData(method, requestPath, requestContext);

        // 2. Authorize -- resolves the source DataAddress (expects raw token, not full
        // header)
        var result = authorizationService.authorize(token, requestData);
        if (result.failed()) {
            monitor.warning("Public API authorization failed: %s %s -- %s".formatted(method, requestPath,
                    result.getFailureDetail()));
            return Response.status(FORBIDDEN).entity(result.getFailureDetail()).build();
        }

        var sourceAddress = result.getContent();

        // 3. Build the upstream request from the resolved DataAddress
        var baseUrl = getPropertyWithFallback(sourceAddress, "baseUrl");
        if (baseUrl == null) {
            monitor.warning("No baseUrl in resolved DataAddress. Properties (values redacted): "
                    + sanitizeForLogging(sourceAddress));
            return Response.status(BAD_GATEWAY).entity("No baseUrl in source DataAddress").build();
        }

        // Append sub-path from the original request (after /public)
        var subPath = requestContext.getUriInfo().getPath();
        var targetUrl = baseUrl;
        if (subPath != null && !subPath.isBlank() && !"/".equals(subPath)) {
            var normalizedBase = baseUrl.endsWith("/") ? baseUrl.substring(0, baseUrl.length() - 1) : baseUrl;
            var normalizedSub = subPath.startsWith("/") ? subPath.substring(1) : subPath;
            targetUrl = normalizedBase + "/" + normalizedSub;
        }

        // Append query parameters
        var queryString = requestContext.getUriInfo().getRequestUri().getQuery();
        if (queryString != null && !queryString.isBlank()) {
            targetUrl += "?" + queryString;
        }

        // Build OkHttp request
        var reqBuilder = new Request.Builder().url(targetUrl);

        // Set method
        if ("GET".equals(method)) {
            reqBuilder.get();
        } else if ("DELETE".equals(method)) {
            reqBuilder.delete();
        } else {
            // For POST, PUT, PATCH -- stream the body to avoid buffering large
            // payloads in memory. OkHttp's RequestBody + Okio will read from
            // the InputStream lazily during the upstream call.
            var inputStream = requestContext.getEntityStream();
            var contentType = requestContext.getMediaType() != null
                    ? requestContext.getMediaType().toString()
                    : "application/octet-stream";
            var mediaType = okhttp3.MediaType.parse(contentType);
            var streamingBody = createStreamingBody(mediaType, inputStream);
            reqBuilder.method(method, streamingBody);
        }

        // Forward auth from DataAddress if configured
        var authKey = getPropertyWithFallback(sourceAddress, "authKey");
        var authCode = getPropertyWithFallback(sourceAddress, "authCode");
        if (authKey != null && authCode != null) {
            reqBuilder.addHeader(authKey, authCode);
        }

        // Forward custom headers from DataAddress (header:X-Foo = bar)
        for (var entry : sourceAddress.getProperties().entrySet()) {
            var key = entry.getKey();
            var prefix = EDC_NAMESPACE + "header:";
            if (key.startsWith(prefix) && entry.getValue() instanceof String val) {
                reqBuilder.addHeader(key.substring(prefix.length()), val);
            } else if (key.startsWith("header:") && entry.getValue() instanceof String val) {
                reqBuilder.addHeader(key.substring("header:".length()), val);
            }
        }

        // 4. Execute the upstream request and stream the response
        try {
            var upstreamResponse = httpClient.newCall(reqBuilder.build()).execute();
            var responseBuilder = Response.status(upstreamResponse.code());

            // Forward relevant upstream headers to the client
            copyHeaderIfPresent(upstreamResponse, responseBuilder, "Content-Type");
            copyHeaderIfPresent(upstreamResponse, responseBuilder, "Content-Length");
            copyHeaderIfPresent(upstreamResponse, responseBuilder, "Cache-Control");
            copyHeaderIfPresent(upstreamResponse, responseBuilder, "ETag");
            copyHeaderIfPresent(upstreamResponse, responseBuilder, "Last-Modified");
            copyHeaderIfPresent(upstreamResponse, responseBuilder, "Content-Disposition");

            var responseBody = upstreamResponse.body();
            if (responseBody != null) {
                responseBuilder.entity(responseBody.byteStream());
            }
            return responseBuilder.build();
        } catch (IOException e) {
            monitor.severe("Failed to proxy request to " + targetUrl, e);
            return Response.status(BAD_GATEWAY).entity("Failed to reach upstream: " + e.getMessage()).build();
        }
    }

    /**
     * Builds the request-data map passed to
     * {@link DataPlaneAuthorizationService#authorize(String, Map)} and ultimately
     * forwarded to {@link DataPlaneAccessControlService#checkAccess} for
     * access-control decisions.
     *
     * <p>
     * The following keys are populated:
     * <ul>
     * <li>{@code "method"} -- the HTTP method (GET, POST, PUT, PATCH, DELETE)</li>
     * <li>{@code "path"} -- the request path relative to the public endpoint</li>
     * <li>{@code "queryParams"} -- the raw query string, if present (may be
     * {@code null})</li>
     * </ul>
     *
     * <p>
     * <strong>Note:</strong> The default {@code DataPlaneAccessControlService}
     * provided by EDC ignores these fields and always grants access. Custom
     * implementations may inspect any or all of these entries to enforce
     * fine-grained access control.
     *
     * @param method         the HTTP method of the incoming request
     * @param path           the request path relative to the public endpoint
     * @param requestContext the JAX-RS request context
     * @return an unmodifiable map of request properties for authorization
     */
    private static Map<String, Object> buildRequestData(String method, String path,
            ContainerRequestContext requestContext) {
        Map<String, Object> data = new HashMap<>();
        data.put("method", method);
        data.put("path", path);
        var queryString = requestContext.getUriInfo().getRequestUri().getQuery();
        if (queryString != null) {
            data.put("queryParams", queryString);
        }
        return Map.copyOf(data);
    }

    /**
     * Returns a log-safe representation of a {@link DataAddress} by redacting
     * values of properties whose keys match any entry in {@link #SENSITIVE_KEYS}.
     * Non-sensitive values are included as-is so operators can still diagnose
     * issues without leaking credentials.
     *
     * @param address the data address to represent
     * @return a string of the form {@code {key1=value1, key2=***, ...}}
     */
    private static String sanitizeForLogging(DataAddress address) {
        return address.getProperties().entrySet().stream()
                .map(e -> {
                    var lower = e.getKey().toLowerCase();
                    var redact = SENSITIVE_KEYS.stream().anyMatch(lower::contains);
                    return e.getKey() + "=" + (redact ? "***" : e.getValue());
                })
                .collect(Collectors.joining(", ", "{", "}"));
    }

    /**
     * Retrieves a string property from a {@link DataAddress}, trying the
     * EDC-namespaced key first and falling back to the plain (un-namespaced) key.
     *
     * <p>
     * DataAddress properties may be stored with the full
     * {@code https://w3id.org/edc/v0.0.1/ns/} prefix or without it, depending on
     * how the address was constructed. This helper encapsulates that lookup so
     * callers don't repeat the fallback logic.
     *
     * @param address      the data address to query
     * @param propertyName the short (un-namespaced) property name, e.g.
     *                     {@code "baseUrl"}
     * @return the property value, or {@code null} if neither key is present
     */
    private static String getPropertyWithFallback(DataAddress address, String propertyName) {
        var value = address.getStringProperty(EDC_NAMESPACE + propertyName);
        return value != null ? value : address.getStringProperty(propertyName);
    }

    /**
     * Creates a streaming {@link okhttp3.RequestBody} that reads from the given
     * {@link InputStream} lazily during the upstream HTTP call, avoiding buffering
     * the entire payload in memory.
     *
     * <p>
     * This is critical for a data-plane component that may proxy large file
     * transfers where loading the full body into a byte array could cause
     * {@link OutOfMemoryError}.
     *
     * @param mediaType   the content type of the body (may be {@code null})
     * @param inputStream the request body stream to forward
     * @return an OkHttp {@link okhttp3.RequestBody} that streams on write
     */
    private static okhttp3.RequestBody createStreamingBody(okhttp3.MediaType mediaType, InputStream inputStream) {
        return new okhttp3.RequestBody() {
            @Override
            public okhttp3.MediaType contentType() {
                return mediaType;
            }

            @Override
            public long contentLength() {
                return -1; // unknown length -- stream until EOF
            }

            @Override
            public void writeTo(BufferedSink sink) throws IOException {
                try (var source = Okio.source(inputStream)) {
                    sink.writeAll(source);
                }
            }
        };
    }

    /**
     * Copies a single header from the upstream OkHttp response to the JAX-RS
     * response builder, if the header is present.
     *
     * @param upstream        the upstream response from OkHttp
     * @param responseBuilder the JAX-RS response being constructed
     * @param headerName      the header name to copy
     */
    private static void copyHeaderIfPresent(okhttp3.Response upstream,
            Response.ResponseBuilder responseBuilder,
            String headerName) {
        var value = upstream.header(headerName);
        if (value != null) {
            responseBuilder.header(headerName, value);
        }
    }
}
