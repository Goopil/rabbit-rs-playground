<?php

namespace Tests\Feature;

use Goopil\RabbitRs\ConnectionException;
use Goopil\RabbitRs\Laravel\Config\ConnectionCompiler;
use Goopil\RabbitRs\Laravel\Console\DoctorProbe;
use Goopil\RabbitRs\Laravel\Exceptions\DelayPluginMissingException;
use Goopil\RabbitRs\Laravel\Support\DelayPluginGuard;
use Goopil\RabbitRs\Laravel\Support\QueueDepthSampler;
use Goopil\RabbitRs\Pool;
use Illuminate\Support\Facades\Artisan;
use Illuminate\Support\Facades\Queue;
use Tests\TestCase;

/**
 * Native (non-management-API) surface pins — every broker endpoint that
 * rides raw AMQP through the pool instead of the management API. These are
 * the fallback paths 0.3.10–0.3.12 added for deployments without the
 * management plugin: passive queue probes (`Pool::size`), passive exchange
 * probes (`Pool::verifyExchange`), the native canary lifecycle
 * (declare/bind/publish/size/clear/deleteQueue), the doctor dead-letter
 * canary without a management_url, the delay-plugin native probe, the
 * QueueDepthSampler native fallback, and the topology command's native
 * exchange verification.
 *
 * The roast connection is the target: direct (no toxiproxy), quiet, and
 * owner of its own dead-letter topology.
 *
 * @group upstream
 */
class RabbitRsNativeSurfaceTest extends TestCase
{
    private const CONNECTION = 'rabbit-rs-roast';

    /** The broker label is the connection name (one connection = one broker). */
    private const BROKER = self::CONNECTION;

    private const QUEUE = 'roast-drain';

    private const DLQ = 'roast-dead';

    private const EXCHANGE = 'laravel.jobs';

    private Pool $pool;

    protected function setUp(): void
    {
        parent::setUp();

        $this->pool = new Pool($this->compiled()['native']);

        // The roast topology is not in setup-topology's canonical set: the
        // driver's connect bring-up declares it — resolve the connection once.
        try {
            Queue::connection(self::CONNECTION)->size(self::QUEUE);
        } catch (\Throwable) {
        }

        // A quiet main queue: the doctor canary must see its own probe first.
        try {
            $this->pool->clear(self::BROKER, self::QUEUE);
        } catch (\Throwable) {
        }
    }

    protected function tearDown(): void
    {
        try {
            $this->pool->clear(self::BROKER, self::QUEUE);
        } catch (\Throwable) {
        }
        try {
            $this->pool->deleteQueue(self::BROKER, 'native-canary');
        } catch (\Throwable) {
        }
        $this->pool->close();
        DelayPluginGuard::reset();

        parent::tearDown();
    }

    /**
     * Broker-side depth is eventually visible after a publish: the quorum
     * queue's stats lag the publish confirm, so poll instead of asserting
     * the count on the first read.
     */
    private function depthReaches(string $queue, int $depth, float $timeoutSeconds = 5.0): int
    {
        $deadline = microtime(true) + $timeoutSeconds;

        do {
            $current = $this->pool->size(self::BROKER, $queue);
            if ($current >= $depth) {
                return $current;
            }
            usleep(100_000);
        } while (microtime(true) < $deadline);

        return $current;
    }

    public function test_size_passive_probe_reports_ready_depth_and_classifies_missing_queues(): void
    {
        $this->publish(self::QUEUE, 'native-size-1');
        $this->publish(self::QUEUE, 'native-size-2');

        // size() doubles as the synchronous flush barrier: a published
        // message is confirmed broker-side before the count returns.
        $this->assertSame(2, $this->depthReaches(self::QUEUE, 2));

        try {
            $this->pool->size(self::BROKER, 'native-no-such-queue');
            $this->fail('a passive probe on a missing queue must throw');
        } catch (ConnectionException $e) {
            $this->assertStringContainsString('NOT-FOUND', $e->getMessage());
            $this->assertStringContainsString('native-no-such-queue', $e->getMessage());
        }
    }

    public function test_verify_exchange_passive_probe_confirms_existence_and_fails_on_missing(): void
    {
        $this->pool->verifyExchange(self::BROKER, self::EXCHANGE);

        try {
            $this->pool->verifyExchange(self::BROKER, 'native-no-such-exchange');
            $this->fail('a passive probe on a missing exchange must throw');
        } catch (ConnectionException $e) {
            $this->assertStringContainsString('NOT-FOUND', $e->getMessage());
            $this->assertStringContainsString('native-no-such-exchange', $e->getMessage());
        }
    }

    public function test_native_canary_lifecycle_declare_bind_publish_flush_clear_delete(): void
    {
        $this->pool->declareQueue(self::BROKER, 'native-canary', 'quorum', true);
        $this->pool->bindQueue(self::BROKER, self::EXCHANGE, 'native-canary', 'native-canary');

        $this->publish('native-canary', 'native-lifecycle-1');
        $this->assertSame(1, $this->depthReaches('native-canary', 1));

        $this->pool->clear(self::BROKER, 'native-canary');
        $this->assertSame(0, $this->depthReaches('native-canary', 0));

        $this->pool->deleteQueue(self::BROKER, 'native-canary');

        try {
            $this->pool->size(self::BROKER, 'native-canary');
            $this->fail('a deleted queue must be gone for the passive probe');
        } catch (ConnectionException $e) {
            $this->assertStringContainsString('NOT-FOUND', $e->getMessage());
        }
    }

    public function test_doctor_dead_letter_canary_rides_the_native_path_without_management_api(): void
    {
        $compiled = $this->compiled();
        $probe = new DoctorProbe;

        // No management_url in the connection config: declare/bind via
        // Pool::declareQueue+bindQueue, consume, terminal reject, verify on
        // the DLQ via basic.get, then purge+delete teardown — all native.
        $error = $probe->deadLetterCanary(
            $compiled['native'],
            self::BROKER,
            self::EXCHANGE,
            self::QUEUE,
            self::DLQ,
            self::CONNECTION,
            ['username' => 'guest', 'password' => 'guest'],
        );

        $this->assertNull($error, $error?->getMessage() ?? '');
    }

    public function test_delay_plugin_guard_native_probe_proves_the_plugin_absent_and_degrades_auto_to_ttl(): void
    {
        config()->set('queue.connections.'.self::CONNECTION.'.management_url', '');
        DelayPluginGuard::reset();

        try {
            DelayPluginGuard::assertPluginEnabled(self::CONNECTION);
            $this->fail('the native probe must prove the delayed-message plugin absent on this broker');
        } catch (DelayPluginMissingException $e) {
            $this->assertStringContainsString(self::CONNECTION, $e->getMessage());
        }

        // auto mode degrades to the ttl buckets once the probe proves absence.
        $this->assertSame('ttl', DelayPluginGuard::resolveAutoMode(self::CONNECTION, 'auto'));
    }

    public function test_queue_depth_sampler_falls_back_to_the_native_passive_probe(): void
    {
        config()->set('queue.connections.'.self::CONNECTION.'.management_url', '');

        $this->publish(self::QUEUE, 'native-sampler-1');
        $this->publish(self::QUEUE, 'native-sampler-2');
        $this->depthReaches(self::QUEUE, 2);

        $sampler = new QueueDepthSampler([
            ['connection' => self::CONNECTION, 'queues' => [self::QUEUE]],
        ]);
        $this->assertSame([self::CONNECTION => 2], $sampler->depths());

        // A missing queue contributes nothing; an all-queue failure reports
        // null so the supervisor leaves the connection out of scaling.
        $partial = new QueueDepthSampler([
            ['connection' => self::CONNECTION, 'queues' => [self::QUEUE, 'native-no-such-queue']],
        ]);
        $this->assertSame([self::CONNECTION => 2], $partial->depths());

        $dead = new QueueDepthSampler([
            ['connection' => self::CONNECTION, 'queues' => ['native-no-such-queue']],
        ]);
        $this->assertSame([self::CONNECTION => null], $dead->depths());
    }

    public function test_topology_command_verifies_exchanges_native_without_management_api(): void
    {
        config()->set('queue.connections.'.self::CONNECTION.'.management_url', '');

        Artisan::call('rabbit-rs:topology');
        $output = Artisan::output();

        // The native path's distinctive marker: exchange existence probed
        // with Pool::verifyExchange, bindings/args explicitly unverified.
        $this->assertStringContainsString("queue '".self::QUEUE."' exists", $output);
        $this->assertStringContainsString("exchange '".self::EXCHANGE."' declared", $output);
        $this->assertStringContainsString('management api not configured: bindings and queue arguments were not verified', $output);
        $this->assertStringNotContainsString('probe failed', $output);
    }

    /**
     * @return array<string, mixed> the full compiled wrapper (native + routes)
     */
    private function compiled(): array
    {
        $config = config('queue.connections.'.self::CONNECTION);
        // The pool's connect bring-up only creates the topology in declare
        // mode (roast-drain/roast-dead are not in setup-topology's set and no
        // worker ran on this connection) — flip the mode for the probe pools.
        $config['topology_mode'] = 'declare';

        return ConnectionCompiler::compile(self::CONNECTION, $config, config('rabbit-rs'));
    }

    private function publish(string $routingKey, string $messageId): void
    {
        $this->pool->publish([
            'broker' => self::BROKER,
            'exchange' => self::EXCHANGE,
            'routing_key' => $routingKey,
            'payload' => 'native-surface pin',
            'message_id' => $messageId,
            'timeout_ms' => 5000,
        ]);
    }
}
