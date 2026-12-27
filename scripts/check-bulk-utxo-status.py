"""Host checks of the real coin-control store and protected metadata persistence."""
from pathlib import Path
import subprocess, tempfile
root = Path(__file__).resolve().parents[1]
work = Path(tempfile.mkdtemp(prefix='KasSigner-Bulk-UTXO-'))
wallet = (root/'KasSigner/Models/WalletStore.swift').read_text()
models = (root/'KasSigner/Models/WalletSyncModels.swift').read_text()
def section(source, start, end):
    a = source.index(start)
    return source[a:source.index(end, a)]
source = section(wallet, 'import Foundation', 'private struct WalletPersistentState')
source += '\nimport Combine\n'
source += section((root/'KasSigner/Models/AppPreferences.swift').read_text(), 'enum KaspaNetwork:', 'enum AppearanceTheme:')
source += section(models, 'struct WalletUTXO:', 'struct WalletSyncPayload:')
source += section(models, 'enum UTXOKYCStatus:', '/// Local metadata only:')
source += 'struct BroadcastLabelAssignment { let profile: WalletProfile; let draft: SendLabelDraft; let changeOutputIndices: [UInt32] }\n'
source += models[models.index('private struct WalletCardMetadata:'):]
(work/'Production.swift').write_text(source)
exe = work/'checks'
subprocess.run(['swiftc',str(root/'KasSigner/Models/WalletProfile.swift'),str(work/'Production.swift'),
                str(root/'Tests/BulkUTXOStatusChecks.swift'),'-o',str(exe)],check=True)
subprocess.run([str(exe)],check=True)
print('Artifacts:',work)
