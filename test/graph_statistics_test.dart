import 'package:flutter_test/flutter_test.dart';
import 'package:wimsy/utils/graph_statistics.dart';

void main() {
  group('graphAverage', () {
    test('averages every sample in the displayed graph window', () {
      expect(graphAverage([0, 2, 0, 1]), 0.75);
    });

    test('returns null for an empty graph', () {
      expect(graphAverage(const []), isNull);
    });
  });

  group('formatGraphAverage', () {
    test('retains fractional sparse loss', () {
      expect(formatGraphAverage(1 / 60), '0.02');
    });

    test('does not add decimals to whole values', () {
      expect(formatGraphAverage(2), '2');
    });
  });

  group('packetLossPercentage', () {
    test('calculates loss from packet totals across the window', () {
      expect(packetLossPercentage([1, 0], [10, 90]), 1);
    });

    test('returns null when no packets were sent', () {
      expect(packetLossPercentage([0], [0]), isNull);
    });
  });

  group('formatPacketLossPercentage', () {
    test('does not display a small non-zero percentage as zero', () {
      expect(formatPacketLossPercentage(0.004), '0.004');
      expect(formatPacketLossPercentage(0.0004), '<0.001');
    });

    test('formats an actual zero without decimals', () {
      expect(formatPacketLossPercentage(0), '0');
    });
  });

  group('formatBitRate', () {
    test('converts a bytes/sec sample into bits per second', () {
      expect(formatBitRate(0), '0 bps');
      expect(formatBitRate(10), '80 bps');
    });

    test('scales up to Kbps for larger byte rates', () {
      expect(formatBitRate(125), '1.0 Kbps');
      expect(formatBitRate(1000), '8.0 Kbps');
    });

    test('scales up to Mbps for larger byte rates', () {
      expect(formatBitRate(125000), '1.0 Mbps');
      expect(formatBitRate(1250000), '10 Mbps');
    });

    test('scales up to Gbps for very large byte rates', () {
      expect(formatBitRate(125000000), '1.0 Gbps');
    });
  });
}
