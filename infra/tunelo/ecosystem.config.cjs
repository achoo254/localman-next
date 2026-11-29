// PM2 ecosystem for production. Each release lives in /var/www/tunelo/releases/<id>; infra/tunelo/activate-incoming.sh
// points /var/www/tunelo/current at it and runs
//   pm2 start /var/www/tunelo/infra/ecosystem.config.cjs --update-env && pm2 save
// with this file as installed by infra/tunelo/setup-server.sh (an admin login), never the copy a release carries.
// The env file stays in /var/www/tunelo, outside the releases, loaded with Node's --env-file flag.
//
// The process runs as the system user `tunelo`, not root: the code of a release comes from CI. It is started as a
// plain binary (`interpreter: "none"`): with a Node interpreter pm2 would load its own ProcessContainerFork.js from
// root's nvm tree, which `tunelo` cannot read. setup-server.sh copies root's Node to /var/www/tunelo/runtime/node.

module.exports = {
	apps: [
		{
			name: "tunelo",
			script: "/var/www/tunelo/runtime/node",
			interpreter: "none",
			args: [
				"--env-file=/var/www/tunelo/.env",
				"/var/www/tunelo/current/server.mjs",
			],
			cwd: "/var/www/tunelo/current",
			uid: "tunelo",
			gid: "tunelo",
			instances: 1,
			exec_mode: "fork",
			// pm2 runs as root: no git metadata lookups (vizion) in the release directory.
			vizion: false,
			autorestart: true,
			max_memory_restart: "500M",
			kill_timeout: 5000,
			env: {
				NODE_ENV: "production",
				// Only nginx reaches the HTTP port; TCP tunnel ports stay public.
				TUNNEL_HOST: "127.0.0.1",
				// IPv6 egress on the server is broken and IPv4 connects can take over 2 s, so Node's default
				// happy eyeballs (250 ms per address) times out: try IPv4 first and give each address 2.5 s.
				NODE_OPTIONS:
					"--dns-result-order=ipv4first --network-family-autoselection-attempt-timeout=2500",
			},
		},
	],
};
