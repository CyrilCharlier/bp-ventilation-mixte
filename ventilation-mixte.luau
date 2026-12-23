-- Ventilation mixte : remplace une opération par plusieurs opérations de
-- signes librement choisis (ex. salaire brut positif et impôt retenu à la
-- source négatif), en conservant la convention native de BankPerfect
-- ([i/N] Tiers et (Total: …) dans le détail).

-- Texte dans la langue de l'interface : bp.language vaut "fr" ou "en" (les
-- extensions sont rechargées quand l'utilisateur change de langue).
local function tr(fr, en)
	return if bp.language == "en" then en else fr
end

local ui = bp.ui
-- Clé de stockage dans le fichier de comptes (bp.store). Elle ne dépend pas
-- de la langue pour que les modèles restent lisibles après un changement FR/EN.
local STORE_KEY = "modeles"

-- Facteur d'échelle interne des montants BankPerfect (dix-millièmes d'unité).
local SCALE = 10000

-- ─────────────────────────── Utilitaires numériques ───────────────────────────

-- Convertit un nombre flottant Luau en entier exact (dix-millièmes d'unité).
-- Travailler en entiers évite les erreurs d'arrondi flottant (ex. 0,1 + 0,2 ~= 0,3)
-- qui pourraient bloquer la vérification d'équilibre exact à la validation.
local function to_units(value)
	if type(value) ~= "number" or value ~= value then
		return 0
	end
	if value >= 0 then
		return math.floor(value * SCALE + 0.5)
	end
	return math.ceil(value * SCALE - 0.5)
end

-- Reconvertit des dix-millièmes entiers vers un nombre Luau pour l'API BankPerfect.
local function from_units(units)
	return units / SCALE
end

-- Formate le montant d'origine pour la mention « (Total: …) » du détail.
-- Reproduit Amount::format(2, decimal_separator()) :
--   - séparateur décimal selon la langue (virgule en FR, point en EN) ;
--   - 2 décimales par défaut, jusqu'à 4 sans zéros de traîne s'il y a des
--     fractions de centime ;
--   - jamais de signe devant zéro (« 0,00 » et non « -0,00 »).
local function format_total(units)
	local sep = if bp.language == "en" then "." else ","
	local sign = if units < 0 then "-" else ""
	local abs_units = math.abs(units)
	local int_part = math.floor(abs_units / SCALE)
	local frac_units = abs_units % SCALE
	local frac_str
	if frac_units % 100 == 0 then
		frac_str = string.format("%02d", math.floor(frac_units / 100))
	else
		frac_str = string.format("%04d", frac_units)
		frac_str = frac_str:gsub("0+$", "")
		if #frac_str < 2 then
			frac_str = frac_str .. string.rep("0", 2 - #frac_str)
		end
	end
	return sign .. tostring(int_part) .. sep .. frac_str
end

-- ─────────────────────────── Utilitaires métier ───────────────────────────

-- Retire les espaces en début et fin de chaîne (tolère une valeur non textuelle).
local function trim(text)
	if type(text) ~= "string" then
		return ""
	end
	return (text:gsub("^%s+", ""):gsub("%s+$", ""))
end

-- Retire un éventuel préfixe de ventilation « [1/2] » en tête du tiers afin de
-- ne pas cumuler les préfixes (« [1/2] [1/3] Tiers ») si on reventile une part.
local function strip_ventilation_prefix(payee)
	local s = trim(payee)
	if s:sub(1, 1) == "[" then
		local close = s:find("]", 1, true)
		if close and close <= 7 and close < #s then
			local inner = s:sub(2, close - 1)
			if inner:match("^%d+/%d+$") then
				return trim(s:sub(close + 1))
			end
		end
	end
	return s
end

-- Retire un éventuel suffixe « (Total: …) » en fin de détail pour ne pas le
-- dupliquer lors d'une reventilation.
local function strip_total_suffix(details)
	local s = trim(details)
	s = s:gsub("%s*%(Total:%s*[^%)]+%)%s*$", "")
	return trim(s)
end

-- Nettoie le détail avant écriture (BankPerfect interdit les retours ligne,
-- tabulations et points-virgules dans les zones texte d'une opération).
local function clean_details_text(details)
	local s = trim(details)
	s = s:gsub("[;\r\n\t]", " ")
	return trim(s)
end

-- Clé de recherche d'un modèle mémorisé dans bp.store : tiers normalisé en
-- minuscules, ou nil si le tiers est vide (on ne mémorise pas sous clé vide).
local function normalize_payee_key(payee)
	local s = trim(payee):lower()
	if s == "" then
		return nil
	end
	return s
end

-- Indexe tous les modes de paiement existants (standard + personnalisés) afin
-- de vérifier qu'un mode restauré depuis bp.store existe toujours.
local function build_valid_modes()
	local set = {}
	for _, m in bp.modes() do
		set[m.name] = true
	end
	return set
end

-- Valide un libellé de catégorie restauré depuis bp.store : renvoie nil si la
-- catégorie a été supprimée ou renommée depuis l'enregistrement du modèle.
local function safe_category(cat)
	if type(cat) ~= "string" or trim(cat) == "" then
		return nil
	end
	local ok, found = pcall(bp.category, cat)
	if ok and found ~= nil then
		return found.label
	end
	return nil
end

-- Choisit un mode par défaut cohérent avec le signe de la ligne :
--   - si le signe correspond à l'opération d'origine, on réutilise son mode ;
--   - sinon « Virement reçu » pour une recette, « Prélèvement » pour une dépense.
local function default_mode_for_sign(sign, orig_sign, orig_mode, valid_modes)
	if orig_sign ~= 0 and sign == orig_sign and valid_modes[orig_mode] then
		return orig_mode
	end
	-- Les noms des modes standard sont toujours en français dans l'API,
	-- quelle que soit la langue de l'interface.
	if sign > 0 then
		if valid_modes["Virement reçu"] then
			return "Virement reçu"
		end
	else
		if valid_modes["Prélèvement"] then
			return "Prélèvement"
		end
	end
	return orig_mode
end

-- Construit la clé unique d'un champ dans state (ex. "p3_amount").
-- Chaque ligne reçoit un identifiant monotone qui n'est jamais réutilisé.
local function row_key(id, field)
	return "p" .. tostring(id) .. "_" .. field
end

-- Retire le préfixe « fichier.luau:ligne: » ajouté par Luau aux erreurs pcall,
-- pour afficher un message lisible à l'utilisateur.
local function clean_error_message(err)
	local msg = tostring(err)
	msg = msg:gsub("^.-:%d+:%s*", "")
	return msg
end

-- ─────────────────────────── Stockage des modèles ───────────────────────────
-- Les modèles sont enregistrés dans le fichier de comptes (chiffré avec lui)
-- sous la forme { [tiers_minuscules] = { parts = { { sign, amount, details,
-- category, mode }, … } } }. Aucune date (BPDate) n'est stockée : seuls des
-- types JSON simples sont persistés, la date étant reprise de l'opération.

local function load_templates()
	local stored = bp.store.get(STORE_KEY)
	if type(stored) == "table" then
		return stored
	end
	return {}
end

-- Renvoie le modèle mémorisé pour un tiers s'il contient au moins 2 parts.
local function get_template(payee_key)
	if not payee_key then
		return nil
	end
	local templates = load_templates()
	local tpl = templates[payee_key]
	if type(tpl) == "table" and type(tpl.parts) == "table" and #tpl.parts >= 2 then
		return tpl
	end
	return nil
end

-- Enregistre ou remplace le modèle associé à un tiers dans le fichier.
local function save_template(payee_key, parts)
	if not payee_key then
		return
	end
	local templates = load_templates()
	templates[payee_key] = { parts = parts }
	bp.store.set(STORE_KEY, templates)
end

-- Supprime le modèle associé à un tiers (si présent).
local function delete_template(payee_key)
	if not payee_key then
		return
	end
	local templates = load_templates()
	if templates[payee_key] ~= nil then
		templates[payee_key] = nil
		bp.store.set(STORE_KEY, templates)
	end
end

-- ─────────────────────────── Déclaration de l'extension ───────────────────────────

bp.extension({
	name = tr("Ventilation mixte", "Mixed split"),
	description = tr(
		"Remplace une opération par plusieurs opérations de signes librement choisis (ex. salaire brut positif et impôt à la source négatif).",
		"Replaces a transaction with multiple transactions of freely chosen signs (e.g. positive gross salary and negative withheld tax)."
	),
	version = "1.0",
	author = "BankPerfect",
})

bp.command({
	id = "ventilation-mixte", -- identifiant stable, indépendant de la langue
	title = tr("Ventilation mixte…", "Mixed split…"),
	icon = "arrows-split",
	shortcut = "Ctrl+Alt+V",
	needs = "selection", -- grisée tant qu'aucune ligne n'est sélectionnée
	menu = { "grid", "operations" }, -- clic droit sur la grille + menu Opérations
	description = tr(
		"Remplace l'opération par plusieurs opérations de signes librement choisis (ex. salaire brut et impôt à la source).",
		"Replaces the transaction with multiple transactions of mixed signs (e.g. gross salary and withheld tax)."
	),
	run = function()
		local ops = bp.selection()
		if #ops == 0 then
			return
		end
		if #ops > 1 then
			ui.alert(
				tr(
					"Sélectionnez une seule opération à ventiler.",
					"Select a single transaction to split."
				),
				{ title = tr("Ventilation mixte", "Mixed split") }
			)
			return
		end

		-- Instantané des propriétés de l'opération d'origine : il restera valide
		-- même après suppression/remplacement ou modification des champs.
		local op = ops[1]
		local account = op.account
		local currency = account.currency
		local orig_units = to_units(op.amount)
		local orig_sign = if orig_units > 0 then 1 elseif orig_units < 0 then -1 else 0
		local orig_date = op.date
		local orig_mark_date = op.mark_date
		local orig_tack = op.tack
		local orig_mode = op.mode
		local orig_cat = op.category
		local orig_fields = op:fields() -- champs supplémentaires (hors champs # internes)
		local is_transfer = op.is_transfer
		-- Si la ligne provient déjà d'une ventilation, on récupère son tiers d'origine.
		local base_payee = if op.split_info then trim(op.split_info.payee) else strip_ventilation_prefix(op.payee)
		local base_details = strip_total_suffix(op.details)
		local payee_key = normalize_payee_key(base_payee)
		local valid_modes = build_valid_modes()
		local total_str = format_total(orig_units)

		-- Alloue une nouvelle ligne avec un identifiant unique (state.next_id).
		-- Ne jamais réutiliser la clé d'une ligne supprimée ou réinitialisée :
		-- le moteur bp.ui.window mémorise le buffer texte saisi par clé, ce qui
		-- réafficherait l'ancien texte (et le marquerait invalide) si la clé
		-- passait à nil.
		-- `mode_manual` évite d'écraser le mode lorsqu'il a été choisi à la main.
		local function alloc_row(s, opts)
			local id = s.next_id
			s.next_id += 1
			local sign = if opts.sign == -1 then -1 else 1
			s[row_key(id, "sign")] = sign
			s[row_key(id, "amount")] = opts.amount
			s[row_key(id, "date")] = opts.date or orig_date
			s[row_key(id, "details")] = opts.details or ""
			s[row_key(id, "category")] = opts.category
			local mode = opts.mode
			if type(mode) ~= "string" or not valid_modes[mode] then
				mode = default_mode_for_sign(sign, orig_sign, orig_mode, valid_modes)
			end
			s[row_key(id, "mode")] = mode
			local row = { id = id, mode_manual = opts.mode_manual == true }
			table.insert(s.rows, row)
			return row
		end

		-- Nettoie les clés d'état d'une ligne retirée pour ne pas encombrer `state`.
		local function clear_row_keys(s, id)
			s[row_key(id, "sign")] = nil
			s[row_key(id, "amount")] = nil
			s[row_key(id, "date")] = nil
			s[row_key(id, "details")] = nil
			s[row_key(id, "category")] = nil
			s[row_key(id, "mode")] = nil
		end

		local function clear_all_rows(s)
			for _, row in s.rows do
				clear_row_keys(s, row.id)
			end
			s.rows = {}
		end

		-- Initialise deux lignes par défaut de signes opposés : la première reprend
		-- le montant, la catégorie et le détail d'origine ; la seconde reste à saisir
		-- (cas typique : salaire net versé → +salaire brut / −impôt à la source).
		local function populate_defaults(s)
			clear_all_rows(s)
			if orig_units > 0 then
				alloc_row(s, {
					sign = 1,
					amount = from_units(orig_units),
					date = orig_date,
					details = base_details,
					category = orig_cat,
					mode = orig_mode,
					mode_manual = false,
				})
				alloc_row(s, {
					sign = -1,
					amount = nil,
					date = orig_date,
					details = "",
					category = nil,
					mode = default_mode_for_sign(-1, orig_sign, orig_mode, valid_modes),
					mode_manual = false,
				})
			elseif orig_units < 0 then
				alloc_row(s, {
					sign = -1,
					amount = from_units(-orig_units),
					date = orig_date,
					details = base_details,
					category = orig_cat,
					mode = orig_mode,
					mode_manual = false,
				})
				alloc_row(s, {
					sign = 1,
					amount = nil,
					date = orig_date,
					details = "",
					category = nil,
					mode = default_mode_for_sign(1, orig_sign, orig_mode, valid_modes),
					mode_manual = false,
				})
			else
				alloc_row(s, {
					sign = 1,
					amount = nil,
					date = orig_date,
					details = base_details,
					category = orig_cat,
					mode = default_mode_for_sign(1, orig_sign, orig_mode, valid_modes),
					mode_manual = false,
				})
				alloc_row(s, {
					sign = -1,
					amount = nil,
					date = orig_date,
					details = "",
					category = nil,
					mode = default_mode_for_sign(-1, orig_sign, orig_mode, valid_modes),
					mode_manual = false,
				})
			end
		end

		-- Restaure les lignes depuis un modèle mémorisé. Les catégories et modes
		-- sont vérifiés (au cas où ils auraient été supprimés), et les dates sont
		-- toujours initialisées à la date de l'opération en cours.
		local function populate_from_template(s, tpl)
			clear_all_rows(s)
			for _, part in tpl.parts do
				local sign = if part.sign == -1 then -1 else 1
				local amount = nil
				if type(part.amount) == "number" and part.amount > 0 then
					amount = from_units(to_units(part.amount))
				end
				alloc_row(s, {
					sign = sign,
					amount = amount,
					date = orig_date,
					details = if type(part.details) == "string" then part.details else "",
					category = safe_category(part.category),
					mode = if type(part.mode) == "string" and valid_modes[part.mode] then part.mode else nil,
					mode_manual = true, -- respecte le mode mémorisé par l'utilisateur
				})
			end
		end

		-- Recalcule en dix-millièmes entiers les totaux de recettes, dépenses,
		-- somme nette, écart par rapport à l'origine, et la validité de chaque ligne.
		local function compute_totals(s)
			local income_units = 0
			local expense_units = 0
			local all_amounts_valid = true
			local all_dates_valid = true
			local line_signed = {}
			local line_abs = {}
			local line_sign = {}

			for idx, row in s.rows do
				local sign = if s[row_key(row.id, "sign")] == -1 then -1 else 1
				local raw_amount = s[row_key(row.id, "amount")]
				local abs_units = 0
				if type(raw_amount) == "number" then
					abs_units = math.abs(to_units(raw_amount))
				end
				if abs_units <= 0 then
					all_amounts_valid = false
				end
				local d = s[row_key(row.id, "date")]
				if not bp.is_date(d) then
					all_dates_valid = false
				end
				local signed = sign * abs_units
				if signed > 0 then
					income_units += signed
				elseif signed < 0 then
					expense_units += signed
				end
				line_sign[idx] = sign
				line_abs[idx] = abs_units
				line_signed[idx] = signed
			end

			local net_units = income_units + expense_units
			local diff_units = orig_units - net_units
			return {
				income = income_units,
				expense = expense_units,
				net = net_units,
				diff = diff_units,
				all_amounts_valid = all_amounts_valid,
				all_dates_valid = all_dates_valid,
				line_sign = line_sign,
				line_abs = line_abs,
				line_signed = line_signed,
			}
		end

		local state = {
			next_id = 1,
			rows = {},
			loaded_template = false,
			has_template = false,
			save_template = payee_key ~= nil,
			error = nil,
		}

		local existing_tpl = get_template(payee_key)
		if existing_tpl then
			populate_from_template(state, existing_tpl)
			state.loaded_template = true
			state.has_template = true
		else
			populate_defaults(state)
		end

		local function find_row_by_id(s, id)
			for idx, row in s.rows do
				if row.id == id then
					return row, idx
				end
			end
			return nil, nil
		end

		local amount_placeholder = if bp.language == "en" then "0.00" else "0,00"
		local details_placeholder = tr(
			"Ex. Salaire brut, Impôt à la source…",
			"e.g. Gross salary, Tax withheld…"
		)

		ui.window({
			title = tr("Ventilation mixte", "Mixed split"),
			icon = "arrows-split",
			size = "large",
			subtitle = tr(
				"Remplace l'opération par plusieurs opérations de signes choisis librement. La somme algébrique doit être égale au montant d'origine.",
				"Replaces the transaction with multiple transactions of freely chosen signs. Their signed sum must match the original amount."
			),
			state = state,
			-- Appelée après chaque modification d'un champ lié à `state`.
			on_change = function(s, key)
				s.error = nil
				local id_str, field = key:match("^p(%d+)_(.+)$")
				if not id_str then
					return
				end
				local id = tonumber(id_str)
				local row = find_row_by_id(s, id)
				if not row then
					return
				end
				if field == "amount" then
					-- Si l'utilisateur saisit un montant négatif (ex. -450), on le
					-- normalise en positif et on bascule le sélecteur sur Dépense (−).
					local val = s[key]
					if type(val) == "number" and val < 0 then
						s[key] = -val
						s[row_key(id, "sign")] = -1
						if not row.mode_manual then
							s[row_key(id, "mode")] = default_mode_for_sign(-1, orig_sign, orig_mode, valid_modes)
						end
					end
				elseif field == "sign" then
					-- Tant que le mode n'a pas été choisi manuellement, il suit le signe.
					local sign = if s[key] == -1 then -1 else 1
					if not row.mode_manual then
						s[row_key(id, "mode")] = default_mode_for_sign(sign, orig_sign, orig_mode, valid_modes)
					end
				elseif field == "mode" then
					-- Marque le mode comme personnalisé pour ne plus le modifier automatiquement.
					row.mode_manual = true
				end
			end,
			view = function(s)
				local totals = compute_totals(s)
				local items = {}

				-- Carte d'origine
				table.insert(items, ui.card({
					ui.row({
						ui.text(tostring(orig_date), { style = "muted" }),
						ui.text(
							if base_payee ~= "" then base_payee else tr("(sans tiers)", "(no payee)"),
							{ style = "strong" }
						),
						ui.pill(orig_mode, "muted"),
						ui.money(from_units(orig_units), { currency = currency, style = "strong" }),
					}),
				}))

				-- Avertissements contextuels
				if is_transfer then
					table.insert(items, ui.notice(
						tr(
							"Cette opération est liée à un transfert : le lien avec l'autre compte sera rompu.",
							"This transaction is linked to a transfer: the link with the other account will be broken."
						),
						{ color = "warning", icon = "warning" }
					))
				end
				if orig_tack == "reconciled" then
					table.insert(items, ui.notice(
						tr(
							"Cette opération est rapprochée : la validation sera refusée si le verrouillage des lignes rapprochées est actif.",
							"This transaction is reconciled: applying will be refused if locked reconciled lines is enabled."
						),
						{ color = "warning", icon = "info" }
					))
				end
				if s.loaded_template then
					table.insert(items, ui.notice(
						tr(
							`Modèle mémorisé pour « {base_payee} » chargé. Vérifiez les montants avant de valider.`,
							`Saved template for “{base_payee}” loaded. Check the amounts before applying.`
						),
						{ color = "accent", icon = "info" }
					))
				end

				-- Indicateurs en direct
				local diff_color = if totals.diff == 0 then "positive" else "warning"
				local diff_icon = if totals.diff == 0 then "check-circle" else "warning"
				local diff_hint
				if totals.diff == 0 and totals.all_amounts_valid then
					diff_hint = tr("Équilibre exact atteint", "Exact balance reached")
				elseif totals.diff == 0 then
					diff_hint = tr("Montants à compléter", "Enter all amounts")
				elseif totals.diff > 0 then
					diff_hint = tr("Il manque des recettes ou réduisez les dépenses", "Add income or reduce expenses")
				else
					diff_hint = tr("Ajoutez des dépenses ou réduisez les recettes", "Add expenses or reduce income")
				end

				table.insert(items, ui.columns({
					ui.stat({
						label = tr("Recettes", "Income"),
						value = ui.money(from_units(totals.income), { currency = currency }),
						icon = "arrow-up-right",
						color = "positive",
					}),
					ui.stat({
						label = tr("Dépenses", "Expenses"),
						value = ui.money(from_units(totals.expense), { currency = currency }),
						icon = "arrow-down-right",
						color = "negative",
					}),
					ui.stat({
						label = tr("Somme nette", "Net total"),
						value = ui.money(from_units(totals.net), { currency = currency }),
						icon = "sigma",
					}),
					ui.stat({
						label = tr("Écart", "Difference"),
						value = ui.money(from_units(totals.diff), { currency = currency }),
						icon = diff_icon,
						color = diff_color,
						hint = diff_hint,
					}),
				}))

				-- Une carte par ligne
				local can_remove = #s.rows > 2
				for idx, row in s.rows do
					local id = row.id
					local sign = totals.line_sign[idx]
					local abs_units = totals.line_abs[idx]
					local signed_units = totals.line_signed[idx]
					local line_icon = if sign > 0 then "arrow-up-right" else "arrow-down-right"
					local preview
					if abs_units > 0 then
						preview = bp.money(from_units(signed_units), currency)
					else
						preview = tr("(montant à saisir)", "(amount needed)")
					end
					local section_title = tr(`Ligne {idx} · {preview}`, `Line {idx} · {preview}`)

					-- Calcule le montant signé exact à donner à cette ligne pour que
					-- la somme globale corresponde au montant d'origine.
					local other_sum = totals.net - signed_units
					local needed_units = orig_units - other_sum
					local can_fill_rest = needed_units ~= 0 and needed_units ~= signed_units
					local fill_label
					if can_fill_rest then
						local needed_str = bp.money(from_units(needed_units), currency)
						fill_label = tr(`Mettre le reste ({needed_str})`, `Fill remainder ({needed_str})`)
					else
						fill_label = tr("Mettre le reste ici", "Fill remainder here")
					end

					table.insert(items, ui.section({
						title = section_title,
						icon = line_icon,
						ui.row({
							ui.choice({
								row_key(id, "sign"),
								label = tr("Sens", "Type"),
								options = {
									{ value = 1, label = tr("Recette (+)", "Income (+)"), icon = "arrow-up-right" },
									{ value = -1, label = tr("Dépense (−)", "Expense (−)"), icon = "arrow-down-right" },
								},
							}),
							ui.amount({
								row_key(id, "amount"),
								label = tr("Montant", "Amount"),
								placeholder = amount_placeholder,
							}),
							ui.date({
								row_key(id, "date"),
								label = tr("Date", "Date"),
							}),
						}),
						ui.row({
							ui.input({
								row_key(id, "details"),
								label = tr("Détail", "Memo"),
								placeholder = details_placeholder,
							}),
							ui.category({
								row_key(id, "category"),
								label = tr("Catégorie", "Category"),
							}),
							ui.mode({
								row_key(id, "mode"),
								label = tr("Mode", "Method"),
							}),
						}),
						ui.row({
							align = "right",
							ui.button({
								tr("Retirer", "Remove"),
								icon = "trash",
								enabled = can_remove,
								on_click = function(st)
									local _, pos = find_row_by_id(st, id)
									if pos then
										table.remove(st.rows, pos)
										clear_row_keys(st, id)
										st.error = nil
									end
								end,
							}),
							ui.button({
								fill_label,
								icon = "equals",
								enabled = can_fill_rest,
								on_click = function(st)
									local t = compute_totals(st)
									local target_row, pos = find_row_by_id(st, id)
									if not target_row or not pos then
										return
									end
									local needed = orig_units - (t.net - t.line_signed[pos])
									if needed == 0 then
										return
									end
									local new_sign = if needed > 0 then 1 else -1
									st[row_key(id, "sign")] = new_sign
									st[row_key(id, "amount")] = from_units(math.abs(needed))
									if not target_row.mode_manual then
										st[row_key(id, "mode")] = default_mode_for_sign(new_sign, orig_sign, orig_mode, valid_modes)
									end
									st.error = nil
								end,
							}),
						}),
					}))
				end

				-- Actions sur la liste des lignes
				local actions = {
					ui.button({
						tr("Ajouter une ligne", "Add line"),
						icon = "plus",
						on_click = function(st)
							local t = compute_totals(st)
							local new_sign
							if t.diff > 0 then
								new_sign = 1
							elseif t.diff < 0 then
								new_sign = -1
							else
								local last = st.rows[#st.rows]
								local last_sign = if last and st[row_key(last.id, "sign")] == -1 then -1 else 1
								new_sign = -last_sign
							end
							alloc_row(st, {
								sign = new_sign,
								amount = nil,
								date = orig_date,
								details = "",
								category = nil,
								mode = default_mode_for_sign(new_sign, orig_sign, orig_mode, valid_modes),
								mode_manual = false,
							})
							st.error = nil
						end,
					}),
					ui.button({
						tr("Réinitialiser", "Reset"),
						icon = "arrow-clockwise",
						on_click = function(st)
							populate_defaults(st)
							st.loaded_template = false
							st.error = nil
						end,
					}),
				}
				if s.has_template and payee_key then
					table.insert(actions, ui.button({
						tr("Oublier le modèle", "Forget template"),
						icon = "trash",
						on_click = function(st)
							delete_template(payee_key)
							st.has_template = false
							st.loaded_template = false
							st.error = nil
							ui.toast(tr("Modèle supprimé", "Template removed"))
						end,
					}))
				end
				table.insert(items, ui.row(actions))

				-- Option de mémorisation par tiers
				if payee_key then
					table.insert(items, ui.switch({
						"save_template",
						label = tr(
							`Mémoriser ce découpage pour « {base_payee} »`,
							`Remember this split for “{base_payee}”`
						),
					}))
				end

				-- Erreur éventuelle à la validation
				if s.error then
					table.insert(items, ui.notice(s.error, { color = "negative", icon = "warning" }))
				end

				return items
			end,
			buttons = function(s)
				local totals = compute_totals(s)
				local n = #s.rows
				local can_submit = n >= 2
					and totals.diff == 0
					and totals.all_amounts_valid
					and totals.all_dates_valid

				-- Le clic sur le bouton de validation constitue une unique étape
				-- d'annulation (Ctrl+Z) : suppression de l'origine + ajout des parts.
				return {
					ui.button({ tr("Annuler", "Cancel"), cancel = true }),
					ui.button({
						tr(`Ventiler en {n} lignes`, `Split into {n} lines`),
						icon = "check",
						primary = true,
						close = true,
						enabled = can_submit,
						on_click = function(st)
							st.error = nil
							-- Double vérification au moment du clic (sécurité défensive).
							local t = compute_totals(st)
							if #st.rows < 2 then
								st.error = tr("Ajoutez au moins deux lignes.", "Add at least two lines.")
								return false
							end
							if not t.all_amounts_valid then
								st.error = tr(
									"Chaque ligne doit avoir un montant strictement positif.",
									"Every line must have a strictly positive amount."
								)
								return false
							end
							if not t.all_dates_valid then
								st.error = tr(
									"Chaque ligne doit avoir une date valide.",
									"Every line must have a valid date."
								)
								return false
							end
							if t.diff ~= 0 then
								local diff_str = bp.money(from_units(t.diff), currency)
								st.error = tr(
									`La somme des lignes ne correspond pas au montant d'origine (écart : {diff_str}).`,
									`The sum of lines does not match the original amount (difference: {diff_str}).`
								)
								return false
							end

							-- Supprime d'abord l'opération d'origine : si elle est verrouillée
							-- (rapprochée), aucune nouvelle ligne n'est créée et la fenêtre
							-- reste ouverte sans perte de saisie. En cas d'erreur ultérieure
							-- pendant account:add, BankPerfect annule tout le lot.
							local ok_del, err_del = pcall(function()
								op:delete()
							end)
							if not ok_del then
								st.error = clean_error_message(err_del)
								return false
							end

							local created = {}
							local template_parts = {}
							local count = #st.rows
							for i, row in st.rows do
								local id = row.id
								local sign = t.line_sign[i]
								local abs_units = t.line_abs[i]
								local signed_units = t.line_signed[i]
								local part_date = st[row_key(id, "date")]
								local part_details = clean_details_text(st[row_key(id, "details")])
								local part_category = st[row_key(id, "category")]
								local part_mode = st[row_key(id, "mode")]
								if type(part_mode) ~= "string" or not valid_modes[part_mode] then
									part_mode = default_mode_for_sign(sign, orig_sign, orig_mode, valid_modes)
								end

								-- Convention native de ventilation BankPerfect :
								-- tiers « [i/N] Tiers » et détail « Détail (Total: X) ».
								local new_payee = if base_payee ~= ""
									then `[{i}/{count}] {base_payee}`
									else `[{i}/{count}]`
								local new_details = if part_details ~= ""
									then `{part_details} (Total: {total_str})`
									else `(Total: {total_str})`

								local new_op = account:add({
									date = part_date,
									-- Si la ligne d'origine était pointée/rapprochée, on conserve sa date de pointage.
									mark_date = if orig_tack == "none" then part_date else orig_mark_date,
									tack = orig_tack,
									mode = part_mode,
									payee = new_payee,
									details = new_details,
									category = part_category,
									amount = from_units(signed_units),
									fields = orig_fields,
								})
								table.insert(created, new_op)
								-- Prépare une entrée JSON simple (sans BPDate) pour bp.store.
								table.insert(template_parts, {
									sign = sign,
									amount = from_units(abs_units),
									details = part_details,
									category = if type(part_category) == "string" then part_category else nil,
									mode = part_mode,
								})
							end

							-- Sélectionne les lignes créées dans la grille et mémorise le modèle si demandé.
							bp.select(created)
							if payee_key and st.save_template then
								save_template(payee_key, template_parts)
							end
							ui.toast(tr(
								`Opération ventilée en {count} lignes`,
								`Transaction split into {count} lines`
							))
							return true
						end,
					}),
				}
			end,
		})
	end,
})
