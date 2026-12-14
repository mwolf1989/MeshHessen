import CoreData
import Foundation

/// Builds an NSManagedObjectModel programmatically, mirroring MeshHessen.xcdatamodeld.
/// Used by SPM tests where the .xcdatamodeld cannot be compiled to .momd.
enum TestModelFactory {

    static func makeModel() -> NSManagedObjectModel {
        let model = NSManagedObjectModel()
        model.entities = [
            nodeEntity(),
            channelEntity(),
            messageEntity(),
            conversationEntity(),
        ]
        return model
    }

    /// Schema shipped before 1.0.18, used to verify the additive message migration.
    static func makeLegacyModel() -> NSManagedObjectModel {
        let model = makeVersion2Model()
        guard let messageEntity = model.entitiesByName["MHMessageEntity"] else { return model }
        messageEntity.properties.removeAll { $0.name == "replyToPacketId" }
        return model
    }

    /// Schema version 6, before the packet markers `isSigned` and `isAutomated`.
    static func makeVersion6Model() -> NSManagedObjectModel {
        let model = makeModel()
        let version7Properties: Set<String> = ["isSigned", "isAutomated"]
        model.entitiesByName["MHMessageEntity"]?.properties.removeAll { version7Properties.contains($0.name) }
        return model
    }

    /// Schema version 5, before the DM encryption flag `isPki`.
    static func makeVersion5Model() -> NSManagedObjectModel {
        let model = makeVersion6Model()
        model.entitiesByName["MHMessageEntity"]?.properties.removeAll { $0.name == "isPki" }
        return model
    }

    /// Schema version 4, before the late-PKI-decryption `cipher` attribute.
    static func makeVersion4Model() -> NSManagedObjectModel {
        let model = makeVersion5Model()
        model.entitiesByName["MHMessageEntity"]?.properties.removeAll { $0.name == "cipher" }
        return model
    }

    /// Schema used by MeshHessen 1.0.18 before context-aware message identity.
    static func makeVersion2Model() -> NSManagedObjectModel {
        let model = makeVersion4Model()
        model.entitiesByName["MHNodeEntity"]?.properties.removeAll {
            $0.name == "isInNodeDatabase"
        }
        guard let messageEntity = model.entitiesByName["MHMessageEntity"] else { return model }
        let version3Properties: Set<String> = [
            "messageUUID", "persistenceKey", "hopCount", "receivedSnr",
            "receivedRssi", "reactionsData",
        ]
        messageEntity.properties.removeAll { version3Properties.contains($0.name) }
        messageEntity.uniquenessConstraints = [["packetId"]]
        return model
    }

    // MARK: - Entities

    private static func nodeEntity() -> NSEntityDescription {
        let e = NSEntityDescription()
        e.name = "MHNodeEntity"
        e.managedObjectClassName = NSStringFromClass(NSManagedObject.self)
        e.properties = [
            int64("nodeNum", optional: false),
            string("nodeId"),
            string("shortName"),
            string("longName"),
            string("displayName"),
            string("distanceText"),
            string("snrText"),
            string("rssiText"),
            string("batteryText"),
            string("lastSeenText"),
            double("latitude"),
            double("longitude"),
            int64("altitude"),
            string("colorHex"),
            string("note"),
            int32("lastHeard"),
            float("snrFloat"),
            int32("rssiInt"),
            int64("batteryLevel"),
            float("voltage"),
            float("channelUtilization"),
            float("airUtilTx"),
            double("distanceMeters"),
            bool("viaMqtt"),
            bool("isPinned"),
            bool("isInNodeDatabase", defaultValue: true),
            int32("lastTracerouteHopCount"),
        ]
        e.uniquenessConstraints = [["nodeNum"]]
        return e
    }

    private static func channelEntity() -> NSEntityDescription {
        let e = NSEntityDescription()
        e.name = "MHChannelEntity"
        e.managedObjectClassName = NSStringFromClass(NSManagedObject.self)
        e.properties = [
            int32("channelIndex", optional: false),
            string("name"),
            string("psk"),
            string("role"),
            bool("uplinkEnabled"),
            bool("downlinkEnabled"),
        ]
        e.uniquenessConstraints = [["channelIndex"]]
        return e
    }

    private static func messageEntity() -> NSEntityDescription {
        let e = NSEntityDescription()
        e.name = "MHMessageEntity"
        e.managedObjectClassName = NSStringFromClass(NSManagedObject.self)
        e.properties = [
            uuid("messageUUID"),
            string("persistenceKey"),
            int64("packetId"),
            int64("replyToPacketId"),
            date("createdAt"),
            string("timeText"),
            string("fromName"),
            int64("fromId"),
            int64("toId"),
            string("messageText"),
            int32("channelIndex"),
            string("channelName"),
            bool("isEncrypted"),
            bool("isViaMqtt"),
            string("senderShortName"),
            string("senderColorHex"),
            string("senderNote"),
            bool("hasAlertBell"),
            string("deliveryState"),
            string("deliveryError"),
            bool("isDirect"),
            int64("partnerNodeId"),
            int32("hopCount"),
            float("receivedSnr"),
            int32("receivedRssi"),
            binary("reactionsData"),
            binary("cipher"),
            bool("isPki"),
            bool("isSigned", defaultValue: false),
            bool("isAutomated", defaultValue: false),
        ]
        e.uniquenessConstraints = [["persistenceKey"]]
        return e
    }

    private static func conversationEntity() -> NSEntityDescription {
        let e = NSEntityDescription()
        e.name = "MHConversationEntity"
        e.managedObjectClassName = NSStringFromClass(NSManagedObject.self)
        e.properties = [
            int64("partnerNodeId", optional: false),
            string("nodeName"),
            string("colorHex"),
            bool("hasUnread"),
            date("updatedAt"),
        ]
        e.uniquenessConstraints = [["partnerNodeId"]]
        return e
    }

    // MARK: - Attribute Helpers

    private static func string(_ name: String, optional: Bool = true) -> NSAttributeDescription {
        let a = NSAttributeDescription()
        a.name = name
        a.attributeType = .stringAttributeType
        a.isOptional = optional
        return a
    }

    private static func int32(_ name: String, optional: Bool = true) -> NSAttributeDescription {
        let a = NSAttributeDescription()
        a.name = name
        a.attributeType = .integer32AttributeType
        a.isOptional = optional
        return a
    }

    private static func int64(_ name: String, optional: Bool = true) -> NSAttributeDescription {
        let a = NSAttributeDescription()
        a.name = name
        a.attributeType = .integer64AttributeType
        a.isOptional = optional
        return a
    }

    private static func double(_ name: String, optional: Bool = true) -> NSAttributeDescription {
        let a = NSAttributeDescription()
        a.name = name
        a.attributeType = .doubleAttributeType
        a.isOptional = optional
        return a
    }

    private static func float(_ name: String, optional: Bool = true) -> NSAttributeDescription {
        let a = NSAttributeDescription()
        a.name = name
        a.attributeType = .floatAttributeType
        a.isOptional = optional
        return a
    }

    private static func bool(
        _ name: String,
        optional: Bool = true,
        defaultValue: Bool? = nil
    ) -> NSAttributeDescription {
        let a = NSAttributeDescription()
        a.name = name
        a.attributeType = .booleanAttributeType
        a.isOptional = optional
        a.defaultValue = defaultValue
        return a
    }

    private static func date(_ name: String, optional: Bool = true) -> NSAttributeDescription {
        let a = NSAttributeDescription()
        a.name = name
        a.attributeType = .dateAttributeType
        a.isOptional = optional
        return a
    }

    private static func uuid(_ name: String, optional: Bool = true) -> NSAttributeDescription {
        let a = NSAttributeDescription()
        a.name = name
        a.attributeType = .UUIDAttributeType
        a.isOptional = optional
        return a
    }

    private static func binary(_ name: String, optional: Bool = true) -> NSAttributeDescription {
        let a = NSAttributeDescription()
        a.name = name
        a.attributeType = .binaryDataAttributeType
        a.isOptional = optional
        return a
    }
}
