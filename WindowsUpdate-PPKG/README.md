# Provisioneringspaket (.ppkg) som installerar alla Windows-uppdateringar

Paketet installerar alla tillgängliga Windows-uppdateringar på en ny dator. Det startar om datorn så många gånger som behövs och tar sedan bort sig självt. Användaren behöver inte göra något.

## Så fungerar det

1. **När .ppkg-filen installeras** körs `Install-WindowsUpdates.ps1` som SYSTEM. Skriptet gör tre saker och avslutas sedan direkt:
   - kopierar sig till `C:\ProgramData\AutoWindowsUpdate\`
   - registrerar den schemalagda aktiviteten **AutoWindowsUpdate**, som körs som SYSTEM vid uppstart, vid inloggning och en gång 2 minuter efter installationen
2. **Den schemalagda aktiviteten** gör följande:
   - väntar på internetanslutning (upp till 30 min)
   - aktiverar *Ta emot uppdateringar för andra Microsoft-produkter*, så att även Microsoft Update används
   - söker efter, laddar ner och installerar alla uppdateringar, inklusive kumulativa uppdateringar, säkerhetsuppdateringar, .NET, Defender och drivrutiner
   - startar om datorn när det behövs och fortsätter automatiskt efter omstarten
   - tar bort aktiviteten och skriptet när inga fler uppdateringar finns
3. Skriptet använder Windows Update Agent API, som är inbyggt i Windows. Inga externa moduler som PSWindowsUpdate behövs, och därför behövs inte heller PowerShell Gallery eller NuGet.

### Omstarter
- **Ingen användare inloggad** (t.ex. under OOBE eller vid inloggningsskärmen): datorn startar om efter 30 sekunder.
- **En användare är inloggad**: användaren får ett meddelande och datorn startar om efter 10 minuter. Tiden går att ändra med `-RebootDelayMinutes`.
- Skriptet ger upp efter högst 8 omstarter (`-MaxRounds`), så att det inte kan fastna i en loop.

### Vad som installeras som standard
| Typ | Standard | Ändra med |
|---|---|---|
| Kumulativa uppdateringar / säkerhetsuppdateringar | Ja | – |
| Drivrutiner från Windows Update | Ja | `-SkipDrivers` |
| Andra Microsoft-produkter (Microsoft Update) | Ja | `-SkipMicrosoftUpdate` |
| Valfria uppdateringar (förhandsversioner) | Nej | `-IncludeOptionalUpdates` |
| Funktionsuppdateringar (ny Windows-version) | Nej | `-IncludeFeatureUpdates` |

## Bygga .ppkg-filen

Paketet byggs i **Windows Configuration Designer (WCD)** på en Windows-dator. WCD finns i [Microsoft Store](https://www.microsoft.com/store/apps/9nblggh4tx22) och i Windows ADK.

1. Starta Windows Configuration Designer och välj **Advanced provisioning**.
2. Ge projektet ett namn, t.ex. `InstallWindowsUpdates`, och klicka **Next**.
3. Välj **All Windows desktop editions** och klicka **Next**. Hoppa över import och klicka **Finish**.
4. Gå till **Runtime settings → ProvisioningCommands → PrimaryContext → Command** i den vänstra panelen.
5. Skriv `InstallWindowsUpdates` i fältet **Name** och klicka **Add**.
6. Markera det nya kommandot och fyll i fälten:
   | Fält | Värde |
   |---|---|
   | CommandFile | Bläddra till `Install-WindowsUpdates.ps1` |
   | CommandLine | `powershell.exe -NoProfile -ExecutionPolicy Bypass -File Install-WindowsUpdates.ps1` |
   | ContinueInstall | `TRUE` |
   | RestartRequired | `FALSE` |
   | ReturnCodeSuccess | `0` |

   Om du vill ändra standardvalen lägger du till parametrarna sist i CommandLine, t.ex.
   `powershell.exe -NoProfile -ExecutionPolicy Bypass -File Install-WindowsUpdates.ps1 -IncludeFeatureUpdates -RebootDelayMinutes 15`
7. Välj **Export → Provisioning package**.
   - Owner: **IT Admin**. Rank: `0`.
   - Kryptering och signering är valfritt. Paketet innehåller inga lösenord.
8. Välj en mapp och klicka **Build**. Du får en `.ppkg`-fil och en `.cat`-fil. Det är `.ppkg`-filen som ska användas.

## Installera paketet på en ny dator

Du kan använda vilket av sätten som helst:

- **Under OOBE (första uppstarten):** sätt i ett USB-minne med `.ppkg`-filen i roten på den första OOBE-skärmen. Du kan också trycka på Windows-tangenten fem gånger och välja paketet.
- **I Windows:** dubbelklicka på `.ppkg`-filen och godkänn, eller gå till *Inställningar → Konton → Åtkomst till arbete eller skola → Lägg till eller ta bort ett etableringspaket*.
- **Med PowerShell (som administratör):**
  ```powershell
  Install-ProvisioningPackage -PackagePath .\InstallWindowsUpdates.ppkg -QuietInstall
  ```

Räkna med **30–90 minuter och flera omstarter**, beroende på hur gammal Windows-avbildningen är och hur snabb uppkopplingen är. För att användarna ska slippa omstarterna helt kan IT installera paketet och låta datorn bli klar innan den lämnas ut.

## Kontrollera status

- **Logg:** `C:\ProgramData\AutoWindowsUpdate\Logs\AutoWindowsUpdate.log`
- **Registret:** `HKLM\SOFTWARE\AutoWindowsUpdate`
  - `Status` = `Pending` / `Running` / `Completed` / `StoppedMaxRounds` / `Cancelled`
  - `Round` = antal omstarter hittills
- Om den schemalagda aktiviteten `AutoWindowsUpdate` inte längre finns är processen klar.

**Avbryta manuellt** (som administratör):
```powershell
powershell.exe -ExecutionPolicy Bypass -File C:\ProgramData\AutoWindowsUpdate\Install-WindowsUpdates.ps1 -Cleanup
```

## Att tänka på

- **WSUS:** om datorn styrs mot WSUS via policy används WSUS och inte Microsoft Update direkt.
- **Intune / Windows Update for Business:** policyer för uppskjutning och deferral följs. En uppdatering som skjuts upp av en policy installeras alltså inte.
- **Microsoft Store-appar** och program från andra leverantörer uppdateras inte. Det här gäller endast Windows Update och Microsoft Update.
- **Bärbara datorer** bör vara anslutna till laddare. Skriptet blockerar viloläge medan det kör.
