plugins {
    `java-library`
    id("application")
    alias(libs.plugins.shadow)
}

dependencies {
    runtimeOnly(project(":dist:bom:dataplane-base-bom"))
    runtimeOnly(project(":dist:bom:dataplane-feature-sql-bom"))
    // HashiCorp Vault
    runtimeOnly(project(":extensions:common:vault:vault-hashicorp"))
    // ParticipantContextConfig — required by vault-hashicorp, not included in dataplane BOM
    runtimeOnly(project(":core:common:participant-context-single-core"))
    runtimeOnly(project(":core:common:participant-context-config-core"))

    // Compile-time deps for HttpPublicEndpointExtension + DataPlanePublicApiController
    implementation(project(":spi:data-plane:data-plane-spi"))
    implementation(project(":spi:common:core-spi"))
    implementation(project(":spi:common:web-spi"))
    implementation(project(":spi:common:http-spi"))
}

application {
    mainClass.set("org.eclipse.edc.boot.system.runtime.BaseRuntime")
}

tasks.shadowJar {
    mergeServiceFiles()
    archiveFileName.set("connector-dp.jar")
    duplicatesStrategy = DuplicatesStrategy.INCLUDE
}

edcBuild {
    publish.set(false)
}
