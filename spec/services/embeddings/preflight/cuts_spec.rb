# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Embeddings::Preflight::Cuts, :aggregate_failures do
  let(:cuts) { described_class.new }

  describe '.checksum' do
    it 'is the same for the same parts in any order, and counts a repeated one' do
      expect(described_class.checksum(%w[one two])).to eq(described_class.checksum(%w[two one]))
      expect(described_class.checksum(%w[one one two])).not_to eq(described_class.checksum(%w[one two]))
      expect(described_class.checksum(%w[onetwo])).not_to eq(described_class.checksum(%w[one two]))
    end
  end

  describe '#of' do
    it 'cuts a text once, however often it is asked, and another text by itself' do
      allow(TextProcessingService).to receive(:new).and_call_original
      first = cuts.of('A first sentence.')
      expect(cuts.of('A first sentence.')).to be(first)
      expect(cuts.of('A second sentence.')).not_to eq(first)
      expect(TextProcessingService).to have_received(:new).twice
    end

    it 'names the size and the checksum of what the splitter yields' do
      expect(cuts.of('One sentence. Another one.')).to have_attributes(size: 1, problem: nil)
      parts = TextProcessingService.new('One sentence. Another one.').split_text_into_fragments
      expect(cuts.of('One sentence. Another one.').checksum).to eq(described_class.checksum(parts))
    end

    it 'finds words the splitter dropped after the last mark' do
      expect(cuts.of('First sentence. tail words without a mark').problem).to eq(:splitter_loss)
    end

    it 'does not count marks or a closing quote the splitter dropped' do
      expect(cuts.of('Was it?! Yes...').problem).to be_nil
      expect(cuts.of('He said "done."').problem).to be_nil
    end

    it 'finds a part without words before anything else' do
      splitter = instance_double(TextProcessingService, split_text_into_fragments: ['Words.', ' '], clean_text: 'Words.')
      allow(TextProcessingService).to receive(:new).and_return(splitter)
      expect(cuts.of('Words.')).to have_attributes(size: 2, problem: :empty_fragment)
    end
  end
end
