variable "name" {
  description = "Projektname aus project.yaml, wie beim Modul core."
  type        = string
}

variable "environment" {
  description = "Umgebung, z. B. dev oder prod."
  type        = string
}

variable "resource_group_name" {
  description = "Resource Group des Projekts (Output resource_group_name von core). Aktionsgruppe, Alarme und Logic App des Health-Checks liegen darin."
  type        = string
}

variable "resource_group_id" {
  description = "ID der Resource Group (Output resource_group_id von core), Geltungsbereich des Budgets."
  type        = string
}

variable "location" {
  description = "Region von Application Insights (Output location von core). Abfrage-Alarme und Logic App liegen in derselben Region."
  type        = string
}

variable "application_insights_id" {
  description = "ID von Application Insights (Output application_insights_id von core)."
  type        = string
}

variable "log_analytics_workspace_id" {
  description = "ID des Log Analytics Workspace (Output log_analytics_workspace_id von core), für den Alarm zum Tageslimit."
  type        = string
}

variable "alert_emails" {
  description = "Empfänger der Alarme und Budget-Warnungen: E-Mail-Adressen oder Verteiler. Dazu kommt owner. Ohne Empfänger und ohne owner das Modul nicht einbinden."
  type        = list(string)
  default     = []
  nullable    = false

  validation {
    # Keine Mindestanzahl: terraform validate prüft die Regel auch bei count = 0, und das Template
    # bindet das Modul ohne Empfänger gar nicht erst ein.
    condition     = alltrue([for e in var.alert_emails : can(regex("^[^@\\s]+@[^@\\s]+[.][^@\\s]+$", e))])
    error_message = "alert_emails: nur gültige E-Mail-Adressen. Ohne Empfänger das Modul per count = 0 weglassen."
  }
}

variable "owner" {
  description = "Besitzer und Ansprechpartner des Projekts als E-Mail-Adresse, z. B. team@example.org (im Template owner in project.yaml). Bekommt alle Alarme und Budget-Warnungen zusätzlich zu alert_emails, ohne doppelte Mail, wenn die Adresse dort schon steht. Steht außerdem als Tag owner an allen Ressourcen. null oder leer: weder Empfänger noch Tag."
  type        = string
  default     = null

  validation {
    condition     = var.owner == null || var.owner == "" || can(regex("^[^@\\s]+@[^@\\s]+[.][^@\\s]+$", var.owner))
    error_message = "owner: eine E-Mail-Adresse, z. B. team@example.org, oder leer."
  }
}

variable "exception_threshold" {
  description = "Alarm, sobald in einer Stunde so viele Exceptions auftreten."
  type        = number
  default     = 5
  nullable    = false

  validation {
    condition     = var.exception_threshold >= 1
    error_message = "exception_threshold: mindestens 1."
  }
}

variable "frequent_alerts" {
  description = "Exceptions und Tageslimit alle 15 Minuten prüfen statt einmal am Tag. Nur für kritische Apps, bei denen jemand auf eine Mail hin sofort handelt: Es sind dann zwei Alarmregeln statt einer. Den Health-Check betrifft es nicht."
  type        = bool
  default     = false
  nullable    = false
}

variable "health_check_url" {
  description = "URL, die der Health-Check ohne Token abruft und die mit 2xx antworten muss, z. B. \"$${module.core.function_app_url}/api/health\". null: kein Health-Check, kein Health-Alarm."
  type        = string
  default     = null
}

variable "health_check_interval_hours" {
  description = "Abstand der Health-Checks in Stunden, 1 bis 12. Jeder Aufruf startet die Function nach einer Ruhephase und schreibt deren Startmeldungen in die Logs."
  type        = number
  default     = 4
  nullable    = false

  validation {
    condition     = floor(var.health_check_interval_hours) == var.health_check_interval_hours && var.health_check_interval_hours >= 1 && var.health_check_interval_hours <= 12
    error_message = "health_check_interval_hours: ganze Stunden von 1 bis 12."
  }
}

variable "budget_amount" {
  description = "Monatsbudget der Resource Group in der Abrechnungswährung. Warnung bei 80 % der tatsächlichen Kosten und wenn die Prognose den Betrag überschreitet. Das Budget warnt nur, es schaltet nichts ab. 0: ausdrücklich kein Budget."
  type        = number
  default     = 5
  nullable    = false

  validation {
    condition     = var.budget_amount >= 0
    error_message = "budget_amount: 0 (kein Budget) oder ein positiver Betrag."
  }
}

variable "key_vault_ids" {
  description = "Key Vaults, deren Secrets mit Ablaufdatum einen Alarm auslösen: 30 Tage vor dem Ablauf (Schweregrad 2) und beim Ablauf (Schweregrad 1). Schlüssel: kurzer Name, Teil der Ressourcennamen, z. B. keyvault; Wert: Ressourcen-ID des Vaults (Output key_vault_id von keyvault). Die Vaults liegen in location. Leer: kein Alarm."
  type        = map(string)
  default     = {}
  nullable    = false

  validation {
    condition     = alltrue([for k in keys(var.key_vault_ids) : can(regex("^[a-z0-9]([a-z0-9-]{0,22}[a-z0-9])?$", k))])
    error_message = "key_vault_ids: Schlüssel aus Kleinbuchstaben, Ziffern und Bindestrichen, höchstens 24 Zeichen, z. B. keyvault."
  }

  validation {
    condition     = alltrue([for id in values(var.key_vault_ids) : can(regex("(?i)^/subscriptions/[^/]+/resourceGroups/[^/]+/providers/Microsoft\\.KeyVault/vaults/[^/]+$", id))])
    error_message = "key_vault_ids: Werte sind Ressourcen-IDs von Key Vaults (/subscriptions/…/providers/Microsoft.KeyVault/vaults/<name>)."
  }
}

variable "tags" {
  description = "Zusätzliche Tags für alle Ressourcen."
  type        = map(string)
  default     = {}
  nullable    = false
}
