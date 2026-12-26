import { useMemo } from "react";
import { DEFAULT_APP_TOKEN_OPTIMIZATION_MODE, type AppTokenOptimizationMode } from "@zcode/shared";
import { TID_SETTINGS_TOKEN_OPTIMIZATION_SEGMENT } from "@zcode/shared/test-ids";
import { useZCodeIntl } from "@/i18n/IntlProvider.js";
import { SettingsRow } from "@/settings/SettingsPageParts.js";
import {
  SettingsSegmentedTabs,
  type SettingsSegmentedTabItem,
} from "@/settings/SettingsSegmentedTabs.js";

export interface TokenOptimizationSettingRowProps {
  mode?: AppTokenOptimizationMode;
  onModeChange: (mode: AppTokenOptimizationMode) => Promise<void>;
}

const SAVER_HIGHLIGHT_KEYS = [
  {
    titleId: "settings.tokenOptimization.saverItem.outlineTitle",
    bodyId: "settings.tokenOptimization.saverItem.outlineBody",
  },
  {
    titleId: "settings.tokenOptimization.saverItem.logsTitle",
    bodyId: "settings.tokenOptimization.saverItem.logsBody",
  },
  {
    titleId: "settings.tokenOptimization.saverItem.parallelTitle",
    bodyId: "settings.tokenOptimization.saverItem.parallelBody",
  },
  {
    titleId: "settings.tokenOptimization.saverItem.cacheTitle",
    bodyId: "settings.tokenOptimization.saverItem.cacheBody",
  },
] as const;

/**
 * 遵循 Apple HIG（清晰分段控件 + 渐进披露内嵌摘要）与 DESIGN.md（text-ui-* / 语义色 / 嵌套圆角）
 * 的 Token 优化档位设置行。
 */
export function TokenOptimizationSettingRow({
  mode = DEFAULT_APP_TOKEN_OPTIMIZATION_MODE,
  onModeChange,
}: TokenOptimizationSettingRowProps) {
  const { intl } = useZCodeIntl();

  const items = useMemo<readonly SettingsSegmentedTabItem<AppTokenOptimizationMode>[]>(
    () => [
      {
        value: "standard",
        label: intl.formatMessage({ id: "settings.tokenOptimization.standard" }),
      },
      {
        value: "saver",
        label: intl.formatMessage({ id: "settings.tokenOptimization.saver" }),
      },
    ],
    [intl],
  );

  return (
    <SettingsRow
      searchId="settings.tokenOptimization"
      label={intl.formatMessage({ id: "settings.tokenOptimization" })}
      description={intl.formatMessage({ id: "settings.tokenOptimizationDescription" })}
      control={
        <div data-testid={TID_SETTINGS_TOKEN_OPTIMIZATION_SEGMENT}>
          <SettingsSegmentedTabs
            items={items}
            value={mode}
            onValueChange={(nextMode) => {
              void onModeChange(nextMode);
            }}
          />
        </div>
      }
      detail={
        mode === "saver" ? (
          <div className="rounded-lg border border-border bg-surface px-3 py-2.5">
            <div className="grid grid-cols-1 gap-x-4 gap-y-2 sm:grid-cols-2">
              {SAVER_HIGHLIGHT_KEYS.map((item) => (
                <div key={item.titleId} className="min-w-0">
                  <div className="text-ui-sm font-medium text-foreground">
                    {intl.formatMessage({ id: item.titleId })}
                  </div>
                  <p className="mt-0.5 text-ui-sm leading-5 text-foreground-subtle">
                    {intl.formatMessage({ id: item.bodyId })}
                  </p>
                </div>
              ))}
            </div>
            <p className="mt-2.5 border-t border-border pt-2 text-ui-sm leading-5 text-foreground-subtlest">
              {intl.formatMessage({ id: "settings.tokenOptimization.mcpTip" })}
            </p>
          </div>
        ) : undefined
      }
    />
  );
}
