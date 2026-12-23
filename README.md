ATTENTION : L'intégration native de cette extension sera mise en place à compter du 24/12/2026 dans BankPerfect. Le dépôt est donc en archive.

# Ventilation mixte — Extension BankPerfect

Extension [Luau](https://luau.org/) pour **BankPerfect** permettant de remplacer une opération par plusieurs opérations de **signes différents** (recettes `+` et dépenses `−`), tout en conservant la convention native de ventilation de BankPerfect.

## Pourquoi cette extension ?

La ventilation classique impose généralement des parts de même signe. **Ventilation mixte** répond aux cas où une opération nette résulte de montants de signes opposés, par exemple :

- **Salaire net reçu** (`+2 500,00 €`) ventilé en :
  - `[1/2] Employeur` · **+3 000,00 €** *(Salaire brut)*
  - `[2/2] Employeur` · **−500,00 €** *(Impôt retenu à la source)*
- **Facture avec avoir ou remise** comptabilisée séparément.
- **Dépense partiellement remboursée** sur une même écriture bancaire.

## Fonctionnalités

- **Signes mixtes** : chaque ligne peut être définie en *Recette (+)* ou *Dépense (−)*. La saisie d'un montant négatif (ex. `-450`) bascule automatiquement la ligne en *Dépense (−)*.
- **Suivi de l'équilibre en temps réel** : affichage des totaux (*Recettes*, *Dépenses*, *Somme nette*, *Écart*) calculés en entiers (dix-millièmes d'unité) pour éviter toute erreur d'arrondi flottant.
- **Complétion automatique du reste** : le bouton **Mettre le reste** sur chaque ligne calcule et applique le montant (et le signe) exact nécessaire pour équilibrer la ventilation.
- **Paramétrage complet par ligne** : sens, montant, date, détail, catégorie et mode de paiement. Tant que le mode n'est pas choisi manuellement, il s'adapte au signe (*Virement reçu* / *Prélèvement* ou mode d'origine).
- **Modèles mémorisés par tiers** :
  - Possibilité de mémoriser un découpage pour un tiers donné directement dans le fichier de comptes (chiffré avec celui-ci via `bp.store`).
  - Rechargement automatique lors de la prochaine ventilation sur le même tiers (avec vérification des catégories/modes existants et reprise de la date de l'opération courante).
  - Possibilité de supprimer un modèle via le bouton **Oublier le modèle**.
- **Convention native BankPerfect** :
  - Tiers formaté en `[i/N] Tiers` et détail complété par `(Total: …)`.
  - Nettoyage automatique d'un éventuel préfixe `[i/N]` ou suffixe `(Total: …)` en cas de reventilation d'une part existante.
- **Conservation des métadonnées et sécurité** :
  - Conserve le pointage/rapprochement, la date de pointage et les champs personnalisés de l'opération d'origine.
  - Avertissements si l'opération est liée à un transfert (le lien sera rompu) ou rapprochée (refus sans perte de saisie si le verrouillage est actif).
  - Remplacement atomique annulable en une seule étape (`Ctrl+Z`) et sélection automatique des lignes créées.
- **Interface bilingue (FR / EN)** : suit automatiquement la langue configurée dans BankPerfect.

## Installation

1. Téléchargez le fichier [`ventilation-mixte.luau`](./ventilation-mixte.luau).
2. Placez-le dans le dossier des extensions de **BankPerfect** (ou ajoutez-le depuis le gestionnaire d'extensions de l'application).
3. Rechargez les extensions si BankPerfect était déjà ouvert.

## Utilisation

1. Sélectionnez **une seule opération** dans la grille des opérations.
2. Lancez **Ventilation mixte…** via l'un des accès suivants :
   - Raccourci clavier : `Ctrl+Alt+V`
   - Clic droit sur la grille → **Ventilation mixte…**
   - Menu **Opérations** → **Ventilation mixte…**
3. Renseignez les différentes lignes (ajoutez ou retirez des lignes si besoin, utilisez **Mettre le reste** pour équilibrer rapidement).
4. Cochez ou décochez l'option **Mémoriser ce découpage pour « … »** selon votre besoin.
5. Une fois l'écart égal à zéro, cliquez sur **Ventiler en N lignes**.

## Contenu du dépôt

- [`ventilation-mixte.luau`](./ventilation-mixte.luau) : code source de l'extension (version `1.0`).
- [`bankperfect.d.luau`](./bankperfect.d.luau) : définitions de types Luau de l'API des extensions BankPerfect pour l'auto-complétion et la vérification de types (ex. avec `luau-lsp` dans VS Code via `"luau-lsp.types.definitionFiles": ["bankperfect.d.luau"]`).
