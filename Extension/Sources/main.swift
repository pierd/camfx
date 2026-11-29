import CoreMediaIO
import Foundation

let providerSource = CamFXProviderSource(clientQueue: nil)
CMIOExtensionProvider.startService(provider: providerSource.provider)
CFRunLoopRun()
