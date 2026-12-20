import 'package:flutter_test/flutter_test.dart';
import 'package:ytm_terminal/services/ytm_client.dart';

void main() {
  group('YtmClient discovery parsers', () {
    test('parses Trend and Yeni sections from FEmusic_explore payload', () {
      final sampleExplore = <String, dynamic>{
        'contents': {
          'singleColumnBrowseResultsRenderer': {
            'tabs': [
              {
                'tabRenderer': {
                  'content': {
                    'sectionListRenderer': {
                      'contents': [
                        {
                          'musicCarouselShelfRenderer': {
                            'header': {
                              'musicCarouselShelfBasicHeaderRenderer': {
                                'title': {
                                  'runs': [
                                    {'text': 'Trend'},
                                  ],
                                },
                              },
                            },
                            'contents': [
                              {
                                'musicResponsiveListItemRenderer': {
                                  'playlistItemData': {'videoId': 'vidTrend1'},
                                  'flexColumns': [
                                    {
                                      'musicResponsiveListItemFlexColumnRenderer': {
                                        'text': {
                                          'runs': [
                                            {'text': 'illüzyon'},
                                          ],
                                        },
                                      },
                                    },
                                    {
                                      'musicResponsiveListItemFlexColumnRenderer': {
                                        'text': {
                                          'runs': [
                                            {'text': 'EDIS • 6,6 Mn görüntüleme'},
                                          ],
                                        },
                                      },
                                    },
                                  ],
                                },
                              },
                            ],
                          },
                        },
                        {
                          'musicCarouselShelfRenderer': {
                            'header': {
                              'musicCarouselShelfBasicHeaderRenderer': {
                                'title': {
                                  'runs': [
                                    {'text': 'Yeni müzik videoları'},
                                  ],
                                },
                              },
                            },
                            'contents': [
                              {
                                'musicTwoRowItemRenderer': {
                                  'title': {
                                    'runs': [
                                      {'text': 'Yeni Çıkan'},
                                    ],
                                  },
                                  'subtitle': {
                                    'runs': [
                                      {'text': 'Sanatçı X • 50 B görüntüleme'},
                                    ],
                                  },
                                  'navigationEndpoint': {
                                    'watchEndpoint': {'videoId': 'vidNew1'},
                                  },
                                },
                              },
                            ],
                          },
                        },
                      ],
                    },
                  },
                },
              },
            ],
          },
        },
      };

      final parsed = YtmClient.parseExploreTracks(sampleExplore);
      expect(parsed.trending.length, 1);
      expect(parsed.trending.first.videoId, 'vidTrend1');
      expect(parsed.trending.first.title, 'illüzyon');
      expect(parsed.trending.first.artist, 'EDIS');
      expect(parsed.trending.first.sourceType, 'TREND');

      expect(parsed.fresh.length, 1);
      expect(parsed.fresh.first.videoId, 'vidNew1');
      expect(parsed.fresh.first.title, 'Yeni Çıkan');
      expect(parsed.fresh.first.artist, 'Sanatçı X');
      expect(parsed.fresh.first.sourceType, 'NEW');
    });

    test('parses popular UC artists from FEmusic_charts payload', () {
      final sampleCharts = <String, dynamic>{
        'contents': {
          'singleColumnBrowseResultsRenderer': {
            'tabs': [
              {
                'tabRenderer': {
                  'content': {
                    'sectionListRenderer': {
                      'contents': [
                        {
                          'musicCarouselShelfRenderer': {
                            'contents': [
                              {
                                'musicResponsiveListItemRenderer': {
                                  'navigationEndpoint': {
                                    'browseEndpoint': {
                                      'browseId': 'UCZpmeLoLLb3vmxgscRyLPgw',
                                    },
                                  },
                                  'flexColumns': [
                                    {
                                      'musicResponsiveListItemFlexColumnRenderer': {
                                        'text': {
                                          'runs': [
                                            {'text': 'Blok3'},
                                          ],
                                        },
                                      },
                                    },
                                    {
                                      'musicResponsiveListItemFlexColumnRenderer': {
                                        'text': {
                                          'runs': [
                                            {'text': '2,35 Mn abone'},
                                          ],
                                        },
                                      },
                                    },
                                  ],
                                },
                              },
                              {
                                'musicResponsiveListItemRenderer': {
                                  'navigationEndpoint': {
                                    'browseEndpoint': {
                                      'browseId': 'MPREb_notAnArtist',
                                    },
                                  },
                                  'flexColumns': [
                                    {
                                      'musicResponsiveListItemFlexColumnRenderer': {
                                        'text': {
                                          'runs': [
                                            {'text': 'Should Skip'},
                                          ],
                                        },
                                      },
                                    },
                                  ],
                                },
                              },
                            ],
                          },
                        },
                      ],
                    },
                  },
                },
              },
            ],
          },
        },
      };

      final artists = YtmClient.parseChartArtists(sampleCharts);
      expect(artists.length, 1);
      expect(artists.first.artistId, 'UCZpmeLoLLb3vmxgscRyLPgw');
      expect(artists.first.name, 'Blok3');
      expect(artists.first.subtitle, '2,35 Mn abone');
    });
  });
}
