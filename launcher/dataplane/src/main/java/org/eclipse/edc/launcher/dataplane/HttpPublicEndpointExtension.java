/*
 *  Registers the HttpData public endpoint generator function and the
 *  JAX-RS public API controller so that consumers can pull data via
 *  EDR bearer tokens.
 *
 *  This replaces the removed data-plane-public-api-v2 extension.
 *  See: https://eclipse-edc.github.io/blog/2026/01/19/data-plane-signaling/
 */

package org.eclipse.edc.launcher.dataplane;

import okhttp3.OkHttpClient;
import org.eclipse.edc.connector.dataplane.spi.Endpoint;
import org.eclipse.edc.connector.dataplane.spi.iam.DataPlaneAuthorizationService;
import org.eclipse.edc.connector.dataplane.spi.iam.PublicEndpointGeneratorService;
import org.eclipse.edc.runtime.metamodel.annotation.Inject;
import org.eclipse.edc.runtime.metamodel.annotation.Setting;
import org.eclipse.edc.spi.system.ServiceExtension;
import org.eclipse.edc.spi.system.ServiceExtensionContext;
import org.eclipse.edc.web.spi.WebService;
import org.eclipse.edc.web.spi.configuration.PortMapping;
import org.eclipse.edc.web.spi.configuration.PortMappingRegistry;

/**
 * Extension that:
 * <ol>
 * <li>Registers the "HttpData" endpoint generator (for EDR URL creation)</li>
 * <li>Registers a {@link PortMapping} for the "public" web context</li>
 * <li>Registers a JAX-RS controller ({@link DataPlanePublicApiController}) that
 * validates EDR tokens and proxies requests to the upstream data source</li>
 * </ol>
 */

public class HttpPublicEndpointExtension implements ServiceExtension {

    public static final String NAME = "HttpData Public Endpoint";
    private static final String PUBLIC_CONTEXT = "public";

    @Setting(description = "Base URL of the data-plane public API, advertised in EDR tokens. "
            + "Must include protocol, host, port, and path -- e.g. http://provider-dp:8383/public. "
            + "The runtime will fail to start if this property is not set.", key = "edc.dataplane.api.public.baseurl", required = true)
    private String publicApiBaseUrl;

    @Setting(description = "Port of the data-plane public API (e.g. 8383)", key = "web.http.public.port", defaultValue = "8383")
    private int publicPort;

    @Setting(description = "Path prefix of the data-plane public API (e.g. /public)", key = "web.http.public.path", defaultValue = "/public")
    private String publicPath;

    @Inject
    private PublicEndpointGeneratorService generatorService;

    @Inject
    private DataPlaneAuthorizationService authorizationService;

    @Inject
    private OkHttpClient okHttpClient;

    @Inject
    private PortMappingRegistry portMappingRegistry;

    @Inject
    private WebService webService;

    @Override
    public String name() {
        return NAME;
    }

    @Override
    public void initialize(ServiceExtensionContext context) {
        // Fail fast if the required base URL is missing or empty
        if (publicApiBaseUrl == null || publicApiBaseUrl.isBlank()) {
            var actual = publicApiBaseUrl == null ? "null" : "blank (\"" + publicApiBaseUrl + "\")";
            throw new IllegalStateException(
                    "Required configuration 'edc.dataplane.api.public.baseurl' is %s. ".formatted(actual)
                            + "This must be the externally reachable URL of the data-plane public API, "
                            + "e.g. http://provider-dp:8383/public");
        }

        // 1. Register the endpoint generator (produces URLs for EDR tokens)
        generatorService.addGeneratorFunction("HttpData", dataAddress -> Endpoint.url(publicApiBaseUrl));
        generatorService.addResponseGeneratorFunction("HttpData",
                () -> Endpoint.url(publicApiBaseUrl + "/responseChannel"));

        // 2. Register the "public" web context port mapping
        portMappingRegistry.register(new PortMapping(PUBLIC_CONTEXT, publicPort, publicPath));

        // 3. Register the JAX-RS controller on the "public" context
        var controller = new DataPlanePublicApiController(authorizationService, okHttpClient, context.getMonitor());
        webService.registerResource(PUBLIC_CONTEXT, controller);

        context.getMonitor().info("Registered HttpData public endpoint: " + publicApiBaseUrl +
                " (port=" + publicPort + ", path=" + publicPath + ")");
    }
}
