# Créer des comptes SAPHIR à partir d’Excel

Le script `scripts/import-saphir-employees.ps1` fonctionne dans PowerShell 5.1 ou 7. Il lit le `.xlsx` sans le modifier et sans installer de module Excel.

Après un déploiement complet, ouvre `SAPHIR-Distribution` et lance le script depuis son dossier `scripts`. Le script est aussi disponible dans le dossier `scripts` de la version installée.

## Préparer le classeur

- Rangée 1 : titre. Rangée 2 : en-têtes. À partir de la rangée 3 : une personne par rangée. Les rangées vides sont ignorées.
- En-têtes : **NOM DE FAMILLE prénom**, **SIGRH**, **CIDP**, **GROUPE**, **SOUS GROUPE**, **ÉCHELON**, **HORAIRE VARIABLE (ADT)**. **TEMPS COMPRIMÉ** est aussi accepté comme dernier en-tête. Le CIDP remplit le champ CIDP du profil GC179.
- Dans la colonne d’horaire, `OUI` active le temps comprimé dans SAPHIR et `NON` conserve l’horaire régulier. Pour un nom composé, le format `DE LA RIVE, Anne-Marie` évite toute ambiguïté.
- Le SIGRH et le CIDP ont neuf chiffres. Si Excel stocke un identifiant comme un nombre, le script remet les zéros initiaux. Pour une cellule texte, saisis les neuf chiffres. Les sous-groupes et échelons sont complétés à deux chiffres.

## Valider et importer

Depuis la racine du dépôt, remplace le chemin du classeur par le tien. Ajoute `-SheetName "Personnel"` si le tableau n’est pas sur la première feuille.

```powershell
# Aperçu sans connexion à SAPHIR
.\scripts\import-saphir-employees.ps1 -WorkbookPath '.\Employes.xlsx'

# Aperçu avec vérification des comptes déjà dans SAPHIR (facultatif)
.\scripts\import-saphir-employees.ps1 -WorkbookPath '.\Employes.xlsx' -CheckExisting

# Import réel : SAPHIR doit être en ligne sur ce poste
$resultat = .\scripts\import-saphir-employees.ps1 -WorkbookPath '.\Employes.xlsx' -Apply
```

Le script demande les identifiants d’un **super admin** pour les deux commandes qui se connectent à SAPHIR. Par défaut, il utilise `http://localhost:8081/`. `-BaseUrl` accepte une autre adresse locale, par exemple celle de la démo.

Une rangée invalide, un doublon dans le classeur ou un CIDP déjà attribué à un autre SIGRH bloque l’import avant toute création. Les comptes existants, actifs ou archivés, sont ignorés. Tu peux relancer le script après un arrêt : il ne recommence pas les comptes déjà créés. Si `$resultat.Interrompu` vaut `True`, consulte `$resultat.Erreurs` et vérifie la rangée indiquée dans **Personnel** avant de relancer.

Sur un serveur plus ancien, le script bloque `-Apply` si le serveur ne peut pas garantir qu’un compte archivé ne sera pas réactivé entre la vérification et la création. Si tu dois importer avant de mettre SAPHIR à jour, ajoute `-AllowLegacyServer` et assure-toi que personne ne crée ni n’archive les mêmes comptes en parallèle.

## Remettre les mots de passe temporaires

Chaque nouveau compte a le rôle **Employé**, peut saisir du temps supplémentaire et doit changer son mot de passe à la première connexion. SAPHIR génère un mot de passe différent pour chaque compte.

Sur Windows, le script conserve les mots de passe dans un fichier chiffré accessible par le même compte Windows sur le même poste. L’emplacement est dans `$resultat.CredentialPath`. Pour récupérer un seul mot de passe, remplace le SIGRH fictif ci-dessous :

```powershell
$comptes = Import-Clixml -LiteralPath $resultat.CredentialPath
($comptes | Where-Object UserName -eq '000123123').GetNetworkCredential().Password
```

Sur macOS, ou avec `-SessionOnly`, aucun fichier de mots de passe n’est écrit : utilise `$resultat.Credentials` tant que la session PowerShell est ouverte. Transmets uniquement le mot de passe de la personne concernée par le canal approuvé par ton équipe. Ne joins pas le fichier des mots de passe à un envoi groupé.
