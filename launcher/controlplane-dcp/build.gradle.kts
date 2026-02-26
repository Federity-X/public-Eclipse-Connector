plugins {
    `java-library`
    id("application")
    alias(libs.plugins.shadow)
}

dependencies {
    runtimeOnly(project(":dist:bom:controlplane-dcp-bom"))
    runtimeOnly(project(":dist:bom:controlplane-feature-sql-bom"))
    // HashiCorp Vault
    runtimeOnly(project(":extensions:common:vault:vault-hashicorp"))
}

application {
    mainClass.set("org.eclipse.edc.boot.system.runtime.BaseRuntime")
}

tasks.shadowJar {
    mergeServiceFiles()
    archiveFileName.set("connector-cp.jar")
    duplicatesStrategy = DuplicatesStrategy.INCLUDE
}

edcBuild {
    publish.set(false)
}
