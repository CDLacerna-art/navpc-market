import React from 'react';
import { ServerOff, Settings, ShieldAlert, Sparkles, Terminal } from 'lucide-react';
import Card from './Card';
import Badge from './Badge';

export default function SiteNotConfigured() {
  return (
    <div className="min-h-screen bg-surface-bg flex flex-col justify-center items-center px-4 py-12 text-content-body antialiased">
      <div className="w-full max-w-xl space-y-6">
        {/* Brand Header */}
        <div className="text-center space-y-2">
          <div className="inline-flex items-center gap-2 px-3 py-1.5 rounded-full bg-blue-50 border border-blue-200 text-xs font-semibold text-brand-dark">
            <span className="w-2 h-2 rounded-full bg-brand-blue" />
            Navotas Polytechnic College • Technopreneurship
          </div>
          <h1 className="text-2xl sm:text-3xl font-extrabold text-content-heading tracking-tight">
            NavPC Market
          </h1>
          <p className="text-xs text-content-muted">
            Independent Student Marketplace
          </p>
        </div>

        {/* Main Alert Card */}
        <Card padding={true} className="border-amber-200/80 shadow-md space-y-6">
          <div className="flex items-start gap-4">
            <div className="w-12 h-12 rounded-2xl bg-amber-50 text-amber-600 flex items-center justify-center shrink-0 border border-amber-200">
              <ServerOff className="w-6 h-6" />
            </div>
            <div className="space-y-1">
              <div className="flex items-center gap-2">
                <Badge variant="warning" size="sm">System Notice</Badge>
                <span className="text-xs font-semibold text-content-heading">Database Disconnected</span>
              </div>
              <h2 className="text-lg font-bold text-content-heading">
                Platform Configuration Required
              </h2>
              <p className="text-xs text-content-muted leading-relaxed">
                NavPC Market is running in live site mode, but connection parameters for the Supabase backend are not configured in this environment.
              </p>
            </div>
          </div>

          <div className="space-y-3 pt-2 border-t border-surface-border text-xs">
            <div className="font-semibold text-content-heading flex items-center gap-1.5">
              <Settings className="w-4 h-4 text-brand-blue" />
              <span>Available Activation Options:</span>
            </div>

            <div className="space-y-2.5">
              <div className="p-3 bg-surface-bg border border-surface-border rounded-xl space-y-1">
                <p className="font-semibold text-content-heading">1. Connect to Live Supabase (Recommended)</p>
                <p className="text-[11px] text-content-muted">
                  Provide your Supabase credentials in your <code className="px-1.5 py-0.5 rounded bg-slate-200 text-slate-800 font-mono text-[10px]">.env</code> file or deployment host:
                </p>
                <pre className="p-2 rounded bg-slate-900 text-slate-100 font-mono text-[10px] overflow-x-auto">
{`VITE_SUPABASE_URL=https://<your-project>.supabase.co
VITE_SUPABASE_ANON_KEY=<your-anon-key>`}
                </pre>
              </div>

              <div className="p-3 bg-surface-bg border border-surface-border rounded-xl space-y-1">
                <p className="font-semibold text-content-heading">2. Enable Offline Demo Mode</p>
                <p className="text-[11px] text-content-muted">
                  For academic evaluation or offline presentation of simulated flows, enable the demo flag:
                </p>
                <pre className="p-2 rounded bg-slate-900 text-slate-100 font-mono text-[10px] overflow-x-auto">
{`VITE_ENABLE_DEMO_MODE=true`}
                </pre>
              </div>
            </div>
          </div>

          {/* Academic Governance Notice */}
          <div className="p-3 rounded-xl bg-blue-50/70 border border-blue-200/80 text-[11px] text-brand-dark flex items-start gap-2.5">
            <ShieldAlert className="w-4 h-4 text-brand-blue shrink-0 mt-0.5" />
            <p className="leading-snug">
              <strong>Strict Academic Governance:</strong> In compliance with Phase 7 production requirements, simulated mock products and demo orders are strictly disabled in unconfigured live environments to prevent data ambiguity.
            </p>
          </div>
        </Card>

        {/* Footer */}
        <p className="text-center text-[11px] text-content-muted">
          NavPC Market is an independent academic project developed by NPC students.
        </p>
      </div>
    </div>
  );
}
