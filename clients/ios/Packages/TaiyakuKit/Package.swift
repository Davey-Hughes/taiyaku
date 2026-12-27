// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "TaiyakuKit",
    platforms: [
        .iOS(.v17),
        .macOS(.v14),
    ],
    products: [
        .library(
            name: "CoreModels",
            targets: ["CoreModels"]
        ),
        .library(
            name: "TaiyakuDesign",
            targets: ["TaiyakuDesign"]
        ),
        .library(
            name: "Storage",
            targets: ["Storage"]
        ),
        .library(
            name: "ArchiveReader",
            targets: ["ArchiveReader"]
        ),
        .library(
            name: "TaiyakuAPI",
            targets: ["TaiyakuAPI"]
        ),
        .library(
            name: "OPDSClient",
            targets: ["OPDSClient"]
        ),
        .library(
            name: "DownloadEngine",
            targets: ["DownloadEngine"]
        ),
        .library(
            name: "ReaderEngine",
            targets: ["ReaderEngine"]
        ),
        .library(
            name: "AppUI",
            targets: ["AppUI"]
        ),
    ],
    dependencies: [
        .package(url: "https://github.com/groue/GRDB.swift.git", from: "7.0.0"),
        .package(url: "https://github.com/weichsel/ZIPFoundation.git", from: "0.9.19"),
    ],
    targets: [
        .target(
            name: "CoreModels"
        ),
        .target(
            name: "TaiyakuDesign"
        ),
        .target(
            name: "Storage",
            dependencies: [
                "CoreModels",
                .product(name: "GRDB", package: "GRDB.swift"),
            ]
        ),
        .target(
            name: "ArchiveReader",
            dependencies: [
                .product(name: "ZIPFoundation", package: "ZIPFoundation"),
            ]
        ),
        .target(
            name: "TaiyakuAPI",
            dependencies: [
                "CoreModels",
                "ArchiveReader",
                "OPDSClient",
            ]
        ),
        .target(
            name: "OPDSClient",
            dependencies: [
                "CoreModels",
                "ArchiveReader",
            ]
        ),
        .target(
            name: "DownloadEngine",
            dependencies: [
                "CoreModels",
                "Storage",
                "ArchiveReader",
                "OPDSClient",
            ]
        ),
        .target(
            name: "ReaderEngine",
            dependencies: [
                "CoreModels",
                "ArchiveReader",
                "TaiyakuAPI",
                "TaiyakuDesign",
            ]
        ),
        .target(
            name: "AppUI",
            dependencies: [
                "CoreModels",
                "Storage",
                "ArchiveReader",
                "TaiyakuAPI",
                "OPDSClient",
                "DownloadEngine",
                "ReaderEngine",
                "TaiyakuDesign",
            ],
            resources: [
                .copy("Resources/Licences"),
            ]
        ),
        .target(
            name: "TestSupport",
            path: "Tests/TestSupport"
        ),
        .testTarget(
            name: "CoreModelsTests",
            dependencies: ["CoreModels"]
        ),
        .testTarget(
            name: "TaiyakuDesignTests",
            dependencies: ["TaiyakuDesign"]
        ),
        .testTarget(
            name: "StorageTests",
            dependencies: ["Storage", "CoreModels"]
        ),
        .testTarget(
            name: "ArchiveReaderTests",
            dependencies: [
                "ArchiveReader",
                .product(name: "ZIPFoundation", package: "ZIPFoundation"),
            ]
        ),
        .testTarget(
            name: "TaiyakuAPITests",
            dependencies: [
                "TaiyakuAPI",
                "CoreModels",
                "ArchiveReader",
                "TestSupport",
            ]
        ),
        .testTarget(
            name: "OPDSClientTests",
            dependencies: [
                "OPDSClient",
                "CoreModels",
                "ArchiveReader",
                "TestSupport",
            ]
        ),
        .testTarget(
            name: "DownloadEngineTests",
            dependencies: [
                "DownloadEngine",
                "CoreModels",
                "Storage",
                "ArchiveReader",
                "OPDSClient",
                "TestSupport",
                .product(name: "ZIPFoundation", package: "ZIPFoundation"),
            ]
        ),
        .testTarget(
            name: "ReaderEngineTests",
            dependencies: [
                "ReaderEngine",
                "CoreModels",
                "ArchiveReader",
                "TaiyakuAPI",
                "TestSupport",
            ]
        ),
        .testTarget(
            name: "ReaderOnScreenTests",
            dependencies: [
                "ReaderEngine",
                "CoreModels",
                "ArchiveReader",
                "TaiyakuAPI",
                "TaiyakuDesign",
                "TestSupport",
                .product(name: "ZIPFoundation", package: "ZIPFoundation"),
            ]
        ),
        .testTarget(
            name: "AppUITests",
            dependencies: [
                "AppUI",
                "CoreModels",
                "Storage",
                "ArchiveReader",
                "OPDSClient",
                "DownloadEngine",
                "TaiyakuAPI",
                "ReaderEngine",
                "TestSupport",
                .product(name: "ZIPFoundation", package: "ZIPFoundation"),
            ]
        ),
    ]
)
