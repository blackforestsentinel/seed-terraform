locals {
  base = "${var.name}-${var.environment}"

  health_check = var.health_check_url != null

  # Das Fenster des Alarms ist länger als der Abstand der Läufe. Scheitern zwei Läufe
  # nacheinander, liegen beide im Fenster, und der Alarm bleibt bestehen; bei einem kürzeren
  # Fenster käme zwischen zwei Läufen eine Entwarnung, obwohl die App noch nicht antwortet.
  health_window = (
    var.health_check_interval_hours < 6 ? "PT6H" :
    var.health_check_interval_hours < 12 ? "PT12H" : "P1D"
  )

  # Leerer Text gilt wie null: Das Template liefert owner: "" aus, bis jemand eine Adresse einträgt.
  owner = var.owner == "" ? null : var.owner

  tags = merge(
    {
      "seed:project"     = var.name
      "seed:environment" = var.environment
      "seed:module"      = "monitoring"
    },
    # Mit owner fällt ein Tag owner aus tags weg, gleich wie geschrieben: merge() unterscheidet
    # Owner und owner, Azure nicht.
    { for k, v in var.tags : k => v if local.owner == null || lower(k) != "owner" },
    # Ohne owner kein Tag, bestehende Ressourcen bleiben dann unverändert.
    local.owner == null ? {} : { owner = local.owner },
  )

  # Der Besitzer bekommt die Meldungen zusätzlich, außer er steht schon unter alert_emails;
  # E-Mail-Adressen unterscheiden in der Praxis nicht nach Groß- und Kleinschreibung. Er kommt
  # ans Ende, so behalten die bisherigen Empfänger ihre Namen mail-0, mail-1, …
  owner_is_recipient = local.owner == null ? true : contains([for e in var.alert_emails : lower(e)], lower(local.owner))
  email_receivers = concat(
    [for i, e in var.alert_emails : { name = "mail-${i}", email = e }],
    local.owner_is_recipient ? [] : [{ name = "owner", email = local.owner }],
  )
}

# Alle Meldungen laufen über diese Gruppe; die Empfänger stehen nur hier.
resource "azurerm_monitor_action_group" "this" {
  name                = "ag-${local.base}"
  resource_group_name = var.resource_group_name
  # Höchstens 12 Zeichen, steht im Betreff jeder Meldung.
  short_name = substr(var.name, 0, 12)
  tags       = local.tags

  dynamic "email_receiver" {
    for_each = local.email_receivers

    content {
      name          = email_receiver.value.name
      email_address = email_receiver.value.email
      # Mit Resource Group und Ressource im Inhalt, daran erkennt man Projekt und Umgebung.
      use_common_alert_schema = true
    }
  }
}

# --- Einmal am Tag (Standard) ----------------------------------------------------

# Eine Regel für Exceptions und Tageslimit, denn Azure berechnet Abfrage-Alarme je Regel: Seltener als
# alle 15 Minuten auszuwerten macht eine Regel nicht billiger, eine Regel weniger schon.
#
# Zustandslos, weil Azure bei mehr als 12 Stunden Abstand keine Entwarnung kennt. Die Uhrzeit lässt
# sich nicht angeben. 26 Stunden Rückblick, damit spät eingetroffene Einträge nicht zwischen zwei
# Auswertungen durchfallen; was in der Überlappung liegt, kann zweimal gemeldet werden.
resource "azurerm_monitor_scheduled_query_rules_alert_v2" "daily" {
  count = var.frequent_alerts ? 0 : 1

  name                = "alert-${local.base}-daily"
  resource_group_name = var.resource_group_name
  location            = var.location
  tags                = local.tags

  display_name = "${local.base}: Auffälligkeiten am letzten Tag"
  description  = <<-TEXT
    Was los war, steht unter „Anlass“ (Dimension).
    Exceptions: In mindestens einer Stunde gab es ${var.exception_threshold} oder mehr. Details unter Application Insights, Failures bzw. Tabelle exceptions.
    Tageslimit: Der Log Analytics Workspace hat sein Tageslimit für Logs erreicht; bis zur täglichen Rücksetzung fehlen Logs. Ursache suchen (Usage and estimated costs) oder das Limit anheben.
  TEXT
  severity     = 2

  scopes                    = [var.log_analytics_workspace_id]
  evaluation_frequency      = "P1D"
  window_duration           = "P1D"
  query_time_range_override = "P2D"
  auto_mitigation_enabled   = false

  criteria {
    # isnotempty(SDKVersion): siehe Regel exceptions.
    query                   = <<-QUERY
      let Ausnahmen = AppExceptions
        | where TimeGenerated > ago(26h) and isnotempty(SDKVersion)
        | summarize Anzahl = count() by bin(TimeGenerated, 1h)
        | where Anzahl >= ${var.exception_threshold}
        | project Anlass = "Exceptions", Anzahl;
      let Limit = _LogOperation
        | where TimeGenerated > ago(26h) and Category =~ "Ingestion" and Detail has "OverQuota"
        | project Anlass = "Tageslimit", Anzahl = 1;
      union Ausnahmen, Limit
      | summarize Anzahl = sum(Anzahl) by Anlass
    QUERY
    time_aggregation_method = "Total"
    metric_measure_column   = "Anzahl"
    operator                = "GreaterThan"
    threshold               = 0

    dimension {
      name     = "Anlass"
      operator = "Include"
      values   = ["*"]
    }
  }

  action {
    action_groups = [azurerm_monitor_action_group.this.id]
  }
}

# --- Exceptions, alle 15 Minuten (frequent_alerts) --------------------------------

# Alle Abfragen enden in einem einzigen Zählwert. Die Meldung verlässt Azure per Mail;
# Nachrichten und Details der Exceptions können Mandantendaten enthalten und bleiben
# deshalb in Application Insights.
resource "azurerm_monitor_scheduled_query_rules_alert_v2" "exceptions" {
  count = var.frequent_alerts ? 1 : 0

  name                = "alert-${local.base}-exceptions"
  resource_group_name = var.resource_group_name
  location            = var.location
  tags                = local.tags

  display_name = "${local.base}: Exceptions häufen sich"
  description  = "In der letzten Stunde gab es mindestens ${var.exception_threshold} Exceptions. Details unter Application Insights, Failures bzw. Tabelle exceptions."
  severity     = 2

  scopes               = [var.application_insights_id]
  evaluation_frequency = "PT15M"
  window_duration      = "PT1H"
  # Eine Mail je Vorfall statt alle 15 Minuten; löst sich auf, sobald die Stunde ruhig ist.
  auto_mitigation_enabled = true

  criteria {
    # Zu jeder unbehandelten Exception im Worker schreibt die Plattform neben dessen Eintrag
    # zwei weitere ohne SDK-Version und Vorgang. Ohne den Filter zählte sie dreifach.
    query                   = <<-QUERY
      exceptions
      | where isnotempty(sdkVersion)
      | summarize Anzahl = count()
    QUERY
    time_aggregation_method = "Total"
    metric_measure_column   = "Anzahl"
    operator                = "GreaterThanOrEqual"
    threshold               = var.exception_threshold
  }

  action {
    action_groups = [azurerm_monitor_action_group.this.id]
  }
}

# --- Health-Check ---------------------------------------------------------------

# Ein Aufruf von außen statt des Health-Checks von App Service: Flex Consumption fährt auf
# null Instanzen herunter, dann gibt es nichts, was eine Instanz prüfen könnte. Ein Alarm auf
# fehlende Requests scheidet aus demselben Grund aus, eine ruhige App ist keine kaputte.
#
# Eine Logic App statt eines Webtests von Application Insights: Webtests laufen höchstens alle
# 15 Minuten. Jeder Aufruf startet nach einer Ruhephase eine Instanz, zehrt am Freikontingent
# der Function und schreibt die Startmeldungen des Hosts in die Logs.
resource "azurerm_logic_app_workflow" "health" {
  count = local.health_check ? 1 : 0

  name                = "logic-${local.base}-health"
  resource_group_name = var.resource_group_name
  location            = var.location
  tags                = local.tags
}

# Ohne Startzeit läuft der erste Durchgang gleich nach dem Anlegen.
resource "azurerm_logic_app_trigger_recurrence" "health" {
  count = local.health_check ? 1 : 0

  name         = "zeitplan"
  logic_app_id = azurerm_logic_app_workflow.health[0].id
  frequency    = "Hour"
  interval     = var.health_check_interval_hours
}

# Ohne Token. Antwortet der Endpunkt nicht mit 2xx, scheitert der Lauf. Die Standard-Wiederholung
# der Logic App (bei Zeitüberschreitung, 408, 429 und 5xx bis zu vier Wiederholungen in wachsendem
# Abstand, Timeout je Versuch zwei Minuten) überbrückt den Kaltstart und kurze Störungen.
resource "azurerm_logic_app_action_http" "health" {
  count = local.health_check ? 1 : 0

  name         = "health"
  logic_app_id = azurerm_logic_app_workflow.health[0].id
  method       = "GET"
  uri          = var.health_check_url
}

# Bis v0.12.0 hieß der Alarm alert-…-health und hing am Webtest. Azure wandelt einen solchen
# Alarm nicht in einen Metrik-Alarm um; der neue Name lässt Terraform ihn ersetzen.
resource "azurerm_monitor_metric_alert" "health" {
  count = local.health_check ? 1 : 0

  name                = "alert-${local.base}-health-check"
  resource_group_name = var.resource_group_name
  description         = "Der Health-Endpunkt hat auch nach mehreren Versuchen nicht erfolgreich geantwortet: ${var.health_check_url}. Details im Ausführungsverlauf der Logic App logic-${local.base}-health."
  severity            = 1
  scopes              = [azurerm_logic_app_workflow.health[0].id]
  frequency           = "PT15M"
  window_size         = local.health_window
  auto_mitigate       = true
  tags                = local.tags

  criteria {
    metric_namespace = "Microsoft.Logic/workflows"
    metric_name      = "RunsFailed"
    aggregation      = "Total"
    operator         = "GreaterThan"
    threshold        = 0
  }

  action {
    action_group_id = azurerm_monitor_action_group.this.id
  }
}

# --- Tageslimit, alle 15 Minuten (frequent_alerts) --------------------------------

# Ist das Tageslimit erreicht (core: log_daily_quota_gb), kommt bis zur Rücksetzung keine
# Telemetrie mehr an (die Stunde legt Azure je Workspace fest), und die Alarme auf Logs bleiben
# still. Diese Meldung schreibt Azure trotzdem.
resource "azurerm_monitor_scheduled_query_rules_alert_v2" "daily_cap" {
  count = var.frequent_alerts ? 1 : 0

  name                = "alert-${local.base}-daily-cap"
  resource_group_name = var.resource_group_name
  location            = var.location
  tags                = local.tags

  display_name = "${local.base}: Tageslimit für Logs erreicht"
  description  = "Der Log Analytics Workspace hat sein Tageslimit erreicht und nimmt bis zur täglichen Rücksetzung keine Telemetrie mehr an; deren Stunde legt Azure je Workspace fest. Bis dahin melden auch die übrigen Alarme nichts. Ursache suchen (Usage and estimated costs) oder das Limit anheben."
  severity     = 2

  scopes                  = [var.log_analytics_workspace_id]
  evaluation_frequency    = "PT15M"
  window_duration         = "PT1H"
  auto_mitigation_enabled = true

  criteria {
    query                   = <<-QUERY
      _LogOperation
      | where Category =~ "Ingestion" and Detail has "OverQuota"
      | summarize Anzahl = count()
    QUERY
    time_aggregation_method = "Total"
    metric_measure_column   = "Anzahl"
    operator                = "GreaterThan"
    threshold               = 0
  }

  action {
    action_groups = [azurerm_monitor_action_group.this.id]
  }
}

# --- Ablauf von Secrets ---------------------------------------------------------

# Key Vault meldet über Event Grid, wenn die aktuelle Version eines Secrets in 30 Tagen abläuft
# (fest, nicht einstellbar) und wenn sie abgelaufen ist. Event Grid macht daraus direkt einen Alarm
# in Azure Monitor an die Aktionsgruppe, ohne Logic App oder eigenen Code dazwischen. Ein Secret
# ohne Ablaufdatum löst nichts aus; Seed erzwingt keines.
locals {
  secret_expiry_events = {
    secret-near-expiry = {
      event_type  = "Microsoft.KeyVault.SecretNearExpiry"
      severity    = "Sev2"
      description = "${local.base}: Ein Secret im Key Vault läuft in 30 Tagen ab. Welches, steht in den Details des Alarms (ObjectName, EXP). Neuen Wert beschaffen und mit neuem Ablaufdatum setzen: az keyvault secret set --expires."
    }
    secret-expired = {
      event_type  = "Microsoft.KeyVault.SecretExpired"
      severity    = "Sev1"
      description = "${local.base}: Ein Secret im Key Vault ist abgelaufen. Key Vault liefert es weiter aus, beim Anbieter gilt es aber meist nicht mehr. Welches, steht in den Details des Alarms (ObjectName). Neuen Wert setzen: az keyvault secret set --expires."
    }
  }

  # Je Vault und Ereignis ein Abonnement, z. B. keyvault/secret-near-expiry.
  secret_expiry_subscriptions = {
    for pair in setproduct(keys(var.key_vault_ids), keys(local.secret_expiry_events)) :
    "${pair[0]}/${pair[1]}" => { vault = pair[0], event = pair[1] }
  }
}

# Azure erlaubt je Vault höchstens ein System-Topic, und es muss in der Region des Vaults liegen;
# location ist hier dieselbe wie im Modul keyvault.
resource "azurerm_eventgrid_system_topic" "key_vault" {
  for_each = var.key_vault_ids

  name                = "egst-${local.base}-${each.key}"
  resource_group_name = var.resource_group_name
  location            = var.location
  source_resource_id  = each.value
  topic_type          = "Microsoft.KeyVault.vaults"
  tags                = local.tags
}

# azapi, weil azurerm (bis 5.x) das Ziel „Azure Monitor alert“ nicht kennt. Dieses Ziel nimmt nur
# Ereignisse im CloudEvents-Schema an.
resource "azapi_resource" "secret_expiry" {
  for_each = local.secret_expiry_subscriptions

  type      = "Microsoft.EventGrid/systemTopics/eventSubscriptions@2025-02-15"
  name      = each.value.event
  parent_id = azurerm_eventgrid_system_topic.key_vault[each.value.vault].id

  body = {
    properties = {
      eventDeliverySchema = "CloudEventSchemaV1_0"
      filter = {
        includedEventTypes = [local.secret_expiry_events[each.value.event].event_type]
      }
      destination = {
        endpointType = "MonitorAlert"
        properties = {
          severity     = local.secret_expiry_events[each.value.event].severity
          description  = local.secret_expiry_events[each.value.event].description
          actionGroups = [azurerm_monitor_action_group.this.id]
        }
      }
    }
  }

  # Azure kann die ID der Aktionsgruppe in anderer Schreibweise zurückgeben; ohne das zeigte jeder
  # Plan eine Änderung, und die Pipeline verlangte jedes Mal eine Freigabe.
  ignore_casing = true

  # Die Abonnements eines Topics nacheinander: Event Grid antwortet auf gleichzeitige Änderungen
  # am selben Topic gelegentlich mit 409 Conflict.
  locks = [azurerm_eventgrid_system_topic.key_vault[each.value.vault].id]
}

# --- Budget ---------------------------------------------------------------------

# Für alle Kosten der Resource Group, also das ganze Projekt in dieser Umgebung. Azure
# rechnet Kosten etwa einmal am Tag ab; die Prognose warnt, bevor der Betrag erreicht ist.
resource "azurerm_consumption_budget_resource_group" "this" {
  count = var.budget_amount > 0 ? 1 : 0

  name              = "budget-${local.base}"
  resource_group_id = var.resource_group_id
  amount            = var.budget_amount
  time_grain        = "Monthly"

  time_period {
    # Azure verlangt den Ersten eines Monats und lehnt Starttermine zu weit in der
    # Vergangenheit ab, ein festes Datum veraltete also. ignore_changes hält den Wert vom
    # Anlegen fest, sonst änderte sich der Plan jeden Monat.
    start_date = formatdate("YYYY-MM-01'T'00:00:00Z", timestamp())
  }

  notification {
    threshold      = 80
    threshold_type = "Actual"
    operator       = "GreaterThanOrEqualTo"
    contact_groups = [azurerm_monitor_action_group.this.id]
  }

  notification {
    threshold      = 100
    threshold_type = "Forecasted"
    operator       = "GreaterThanOrEqualTo"
    contact_groups = [azurerm_monitor_action_group.this.id]
  }

  lifecycle {
    ignore_changes = [time_period]
  }
}
