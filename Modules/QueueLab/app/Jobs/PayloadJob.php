<?php

namespace Modules\QueueLab\Jobs;

use Illuminate\Bus\Queueable;
use Illuminate\Contracts\Queue\ShouldQueue;
use Illuminate\Foundation\Bus\Dispatchable;
use Illuminate\Queue\InteractsWithQueue;
use Illuminate\Queue\SerializesModels;

/* Probe job whose serialized payload is configurable — used to cross the
   native publishBatch bounds (256 messages / 1 MiB cumulative) on purpose. */
class PayloadJob implements ShouldQueue
{
    use Dispatchable, InteractsWithQueue, Queueable, SerializesModels;

    public int $tries = 3;

    public function __construct(
        public int $id,
        public string $payload = '',
    ) {}

    public function tags(): array
    {
        return ['job:payload-probe'];
    }

    public function handle(): void {}
}
