# Citri behind its OpenAI-compatible API, for a nixllm ui card (llama.backend = "citri" or "citri-glimmer").
# usage: citri-server MODEL.gguf [--draft FILE] [--ngram-table FILE] [--mmproj FILE] [--cache-mib N] [--plain-model NAME]
# --mmproj turns image input on (encoded on the GPU at PCI address CITRI_VISION_GPU, else on the CPU, ~17 s each). --plain-model: requests for this model name don't
# think unless they ask to, for clients that can't say so and cap the answer (super-badger's image decode model).
# The rest comes from CITRI_* (wrx80-local-ai.nix's launch script): GPU (Vulkan index), CTX, REASONING, HOST, PORT,
# API_KEY_FILE.
require 'optparse'
require 'rack'
require 'rack/utils'
require 'rackup'
require 'tmpdir'

FAMILY = ARGV.shift
BASE = case FAMILY
       when 'qwen4'
         require 'citri/engine/qwen4/rx7900xtx'
         Citri::Engine::Qwen4::RX7900XTX
       when 'glimmer'
         require 'citri/engine/museglimmer15/rx7900xtx'
         Citri::Engine::MuseGlimmer15::RX7900XTX
       else abort "citri: unknown family #{FAMILY.inspect}"
       end

class NixllmCitri < BASE
  # Clients of the other engines send "none" (and "medium"); Citri's levels are off, low, high and xhigh.
  EFFORT = {'none' => 'off', 'minimal' => 'low', 'medium' => 'high', 'max' => 'xhigh'}.freeze
  attr_writer :api_key, :plain_model

  def prepare(request)
    effort = request.data['reasoning_effort']
    effort ||= 'none' if @plain_model && request.data['model'] == @plain_model
    return super unless EFFORT.key?(effort)
    super(request.dup.tap { |r| r.data = request.data.merge('reasoning_effort' => EFFORT[effort]) })
  end

  def call(env)
    path = env['PATH_INFO']
    if @api_key && path != '/health' && !Rack::Utils.secure_compare(env['HTTP_AUTHORIZATION'].to_s, "Bearer #{@api_key}")
      return openai_error(401, 'Invalid API key')
    end
    return super unless path == '/metrics'
    [200, {'content-type' => 'text/plain; version=0.0.4'}, [metrics]]
  end

  # llama-server's names, which the badger endpoint and 'nixllm tps' read. The speeds are the last answer's.
  def count(timings)
    @totals ||= Hash.new(0)
    return unless timings
    @totals[:prompt] += timings[:prompt_n].to_i
    @totals[:predicted] += timings[:predicted_n].to_i
    @last = timings
  end

  private def metrics
    totals, last = @totals || Hash.new(0), @last || {}
    {prompt_tokens_total: totals[:prompt], tokens_predicted_total: totals[:predicted],
     prompt_tokens_seconds: last[:prompt_per_second].to_f, predicted_tokens_seconds: last[:predicted_per_second].to_f,
     requests_processing: Citri::OpenAI::SLOT.locked? ? 1 : 0, requests_deferred: 0}
      .map { |name, value| "llamacpp:#{name} #{value}\n" }.join
  end
end

opts = {}
OptionParser.new do |o|
  o.on('--draft FILE') { |v| opts[:draft] = v }
  o.on('--ngram-table FILE') { |v| opts[:table] = v }
  o.on('--mmproj FILE') { |v| opts[:mmproj] = v }
  o.on('--plain-model NAME') { |v| opts[:plain] = v }
  o.on('--cache-mib N', Integer) { |v| opts[:cache] = v }
end.parse!
model = File.realpath(ARGV.fetch(0))
model_id = File.basename(model, '.gguf').sub(/-00001-of-\d+\z/, '')
env = ->(name, default = nil) { v = ENV["CITRI_#{name}"].to_s; v.empty? ? default : v }

# The engine looks for the n-gram table as shard 2 beside shard 1. Quants that share another quant's table get a
# folder of links with matching names.
if opts[:table]
  links = Dir.mktmpdir('citri-')
  at_exit { FileUtils.remove_entry(links, true) }
  File.symlink(model, "#{links}/model-00001-of-00002.gguf")
  File.symlink(File.realpath(opts[:table]), "#{links}/model-00002-of-00002.gguf")
  model = "#{links}/model-00001-of-00002.gguf"
end

args = {model: model, draft: opts[:draft], vision: !!opts[:mmproj], mmproj: opts[:mmproj], gpu: env['GPU'], context_size: env['CTX', '131072'],
        reasoning: env['REASONING', 'high'], model_id: model_id, cache_storage: :ram, cache_size: opts[:cache] || 8192}
# One penalty with and without thinking: a change of sampler rebuilds Qwen4's GPU graph, about 7 s.
args[:presence_penalty] = 0.0 if FAMILY == 'qwen4'
# Muse often calls a tool as "websearch.websearch"; the strict parser returns those calls as text.
args[:tolerant_tool_calls] = true if FAMILY == 'glimmer'
engine = NixllmCitri.new(**args)
engine.plain_model = opts[:plain]
key = env['API_KEY_FILE']
engine.api_key = File.read(key).strip if key
engine.observe { |event, fields| engine.count(fields[:timings]) if event == :finish }
begin
  Rackup::Handler::WEBrick.run(engine, Host: env['HOST', '127.0.0.1'], Port: Integer(env['PORT', '8080']),
                               AccessLog: [], MaxClients: 8) do |server|
    %w[TERM INT].each { |sig| trap(sig) { server.shutdown } }
  end
ensure
  engine.close
end
