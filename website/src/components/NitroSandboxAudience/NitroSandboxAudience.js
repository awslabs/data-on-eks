import React from 'react';
import {
  Building2,
  ChartCandlestick,
  FileCode2,
  Gpu,
  Handshake,
  Landmark,
  Layers,
  Lock,
  ChartNoAxesCombined,
  NotebookPen,
  Package,
  Scale,
  Server,
  ShieldAlert,
  Sparkles,
  Users,
} from 'lucide-react';
import styles from './NitroSandboxAudience.module.css';

const AUDIENCES = [
  {
    tone: 'violet',
    Icon: Landmark,
    title: 'Banks, insurers and regulated teams',
    hook: 'One bad job stays one bad job.',
    text: 'Fraud, risk and trading can share nodes, with a hardware-enforced boundary between their executors.',
    jobs: [
      { Icon: ShieldAlert, label: 'Fraud' },
      { Icon: Scale, label: 'Risk' },
      { Icon: ChartCandlestick, label: 'Trading' },
    ],
  },
  {
    tone: 'cyan',
    Icon: Layers,
    title: 'Platform teams with many tenants',
    hook: 'Share the nodes, not the kernel.',
    text: 'Pack business units and customers onto shared nodes instead of keeping a node pool for each one.',
    jobs: [
      { Icon: Building2, label: 'Finance' },
      { Icon: ChartNoAxesCombined, label: 'Sales' },
      { Icon: Users, label: 'Clients' },
    ],
  },
  {
    tone: 'coral',
    Icon: FileCode2,
    title: "Teams running code they didn't write",
    hook: 'Run it without having to trust it.',
    text: 'Customer JARs, third-party libraries, notebooks and AI-generated code each stay inside their own VM.',
    jobs: [
      { Icon: Package, label: 'JARs' },
      { Icon: NotebookPen, label: 'Notebooks' },
      { Icon: Sparkles, label: 'AI code' },
    ],
  },
];

const SKIP = [
  {
    Icon: Handshake,
    title: 'One trusted team',
    text: 'Every job in the cluster belongs to people who already trust each other.',
  },
  {
    Icon: Gpu,
    title: 'GPU executors',
    text: "Sandboxes don't support GPU passthrough.",
  },
];

export default function NitroSandboxAudience() {
  return (
    <div className={styles.wrapper}>
      <div className={styles.grid}>
        {AUDIENCES.map(({ tone, Icon, title, hook, text, jobs }) => (
          <div key={title} className={`${styles.card} ${styles[tone]}`}>
            <div className={styles.scene} aria-hidden="true">
              <div className={styles.jobs}>
                {jobs.map(({ Icon: JobIcon, label }) => (
                  <div key={label} className={styles.job}>
                    <Lock className={styles.lock} size={12} strokeWidth={2.5} />
                    <JobIcon size={24} strokeWidth={1.8} />
                    <span>{label}</span>
                  </div>
                ))}
              </div>
              <div className={styles.node}>
                <Server size={14} /> One shared EC2 node
              </div>
            </div>
            <div className={styles.body}>
              <div className={styles.title}>
                <span className={styles.icon} aria-hidden="true">
                  <Icon size={20} />
                </span>
                {title}
              </div>
              <div className={styles.hook}>{hook}</div>
              <div className={styles.text}>{text}</div>
            </div>
          </div>
        ))}
      </div>

      <div className={styles.skip}>
        <div className={styles.skipTitle}>You can skip this if you have</div>
        <div className={styles.skipItems}>
          {SKIP.map(({ Icon, title, text }) => (
            <div key={title} className={styles.skipItem}>
              <Icon size={24} strokeWidth={1.8} aria-hidden="true" />
              <div>
                <strong>{title}</strong>
                <div>{text}</div>
              </div>
            </div>
          ))}
        </div>
      </div>
    </div>
  );
}
