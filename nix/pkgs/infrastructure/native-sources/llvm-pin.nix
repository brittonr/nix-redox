# libc++, libc++abi and libunwind for the guest recipe (native-userspace-build.nix):
# the LLVM release the host's Redox fork of llvm-project
# (nix/pkgs/userspace/libcxx-redox.nix, 9c9daa44) is based on. llvm-runtimes.patch
# carries the fork's changes and the host recipe's source edits; the flake check
# libcxx-source-agreement compares the prepared tree with the host's.
let
  release = "https://github.com/llvm/llvm-project/releases/download/llvmorg-21.1.2";
in
{
  # NAR hashes of the unpacked release tarballs (`fetchTarball`'s hash).
  libcxx = {
    url = "${release}/libcxx-21.1.2.src.tar.xz";
    narHash = "sha256-irr2ZSY0g7ALy+6CXGI41oUGcMPA9IN9PgWoPTCWecQ=";
  };
  libcxxabi = {
    url = "${release}/libcxxabi-21.1.2.src.tar.xz";
    narHash = "sha256-9vE2/fFyS0aGSg0milEM4P/uzyETCMGv4QJhbaMw4rU=";
  };
  libunwind = {
    url = "${release}/libunwind-21.1.2.src.tar.xz";
    narHash = "sha256-GmLreEtoyHMXr6mZgZ7NS1ZaS9leB9eMbISeN7qmfqw=";
  };
  # No libc tarball is released: the LLVM libc headers libc++'s from_chars
  # includes, at the llvmorg-21.1.2 commit, by path and SHA-256. The list is
  # the libc/ part of `clang -M` over the host build's compile commands; a
  # header missing after an LLVM update fails the guest compile.
  libc = {
    url = "https://raw.githubusercontent.com/llvm/llvm-project/b708aea0bc7127adf4ec643660699c8bcdde1273";
    files = {
      "libc/hdr/errno_macros.h" = "6acfe7585df39741d0df9ba7e2a3c545e021b85ac0ebdaed81be835e32630e89";
      "libc/hdr/fenv_macros.h" = "8d15840942fac42b479061522174ed20b43896afe66afbc2c53fec92d2faeed1";
      "libc/hdr/float_macros.h" = "84967a9f6b97010c64f30641fdecc4ca84c9fd6efd955a3937e918e2d6b2cf10";
      "libc/hdr/limits_macros.h" = "46031d2df427a3d6e25c3c4091a62529cc1ce9607376f5c22e1dc05cf2fbb668";
      "libc/include/llvm-libc-macros/float-macros.h" = "daf1a4104c7ed73d89049f6a8d40660cef78951f01de6fcf688788eb5065bbd4";
      "libc/include/llvm-libc-macros/float16-macros.h" = "e3e18a3d3884a221b996aef98620e4ee3e42d8809e390c6c274f73faf0da78c1";
      "libc/include/llvm-libc-macros/stdfix-macros.h" = "b760f61b4da46e9c8b763e891affe087dfb89553b6ecb4985567cb1b13c8aae8";
      "libc/include/llvm-libc-types/cfloat128.h" = "c967e7a91e690e1eee360fbd33b0a70c6fa2c6d754e2ed867e650ad27e8dc69b";
      "libc/include/llvm-libc-types/cfloat16.h" = "d44556dcdf688ccfa1e4805dff1e8d8586d5f90dbb1818d5ceb786fba2816940";
      "libc/include/llvm-libc-types/float128.h" = "940638bee993f2c4e5e96c66ea97478d1067131797a379db416b9d09240f4d82";
      "libc/shared/fp_bits.h" = "4f2e29e66446ae730c2b33d852352bece3122954888587dcb4f13a738f6867e5";
      "libc/shared/libc_common.h" = "5f7da0d0c1bf1eb1cebf6e6c5fa7512dfcf96e5df5d7c7bcdfb39524be139605";
      "libc/shared/str_to_float.h" = "c700e195521320ad601f2e6072a763f0708a7a59b1a6528e5e1df2c3fb11e780";
      "libc/shared/str_to_integer.h" = "ff36bccd241a13723659e1b41cb559d08a17d23c63ca3b102b950aa5072da709";
      "libc/src/__support/CPP/array.h" = "dfda1b4f82e9b261acf54dd720a73c6cc9713109a95a4f8a9d3cd15a1ed155cb";
      "libc/src/__support/CPP/bit.h" = "a5a1af2c17bbddf803d88c43abc03d9208efa1889e1cdf21d9f28cad7f3ee216";
      "libc/src/__support/CPP/iterator.h" = "16e50508dcb40ed48e5f03fcc90aa29568222409fb5227ae2216f7066155796d";
      "libc/src/__support/CPP/limits.h" = "268b3946d33d0adb83b2894511dcbec14ce71c6011f2cf313df5301d6aa4bb54";
      "libc/src/__support/CPP/optional.h" = "94ebea1e0ba9a2eed6d0a0b58575cbb85fce3806b92c706dab13ff9c6baa1994";
      "libc/src/__support/CPP/string_view.h" = "f85b07908b67cdc3c037782227a5ea3333befd77c4c3e89f34d6ca67bc317c8a";
      "libc/src/__support/CPP/type_traits.h" = "75bb93fa75f54abfcfbb05253cdd407ac476b0ce2fb4e8bb3892af32d4016b80";
      "libc/src/__support/CPP/type_traits/add_lvalue_reference.h" = "922ccbd50ba6aa312dba09f34f5a273024dd60f5fcc164b143f3ee36df4b09a8";
      "libc/src/__support/CPP/type_traits/add_pointer.h" = "41129ca66f61c275f4f141dc1b51262dc7a177e951b2904803609864dd659a72";
      "libc/src/__support/CPP/type_traits/add_rvalue_reference.h" = "22d9d1d1c7ddb951a850d5609856f702b650f020388d7c49940b0f0f06ad0178";
      "libc/src/__support/CPP/type_traits/aligned_storage.h" = "c30bad387a0e992db668532acb6e6d1a311f2004ffbdb17b29c1ffc33fe6a795";
      "libc/src/__support/CPP/type_traits/always_false.h" = "ab9f97d0b3e128fc22f67086d7854b35dbeec1b8fdd7de66792e24f9f5132597";
      "libc/src/__support/CPP/type_traits/bool_constant.h" = "a4d91d87d201d6953c68fdbbfbcd6e009bfc1e4d3468f2779fcf468a39873032";
      "libc/src/__support/CPP/type_traits/conditional.h" = "9a4a2074bdc737b7e1ab586b5062617178da7def7b29b0d62b1f9c31c59c5656";
      "libc/src/__support/CPP/type_traits/decay.h" = "1680751c40cc6f1ee9d30a8e672391bad151109d230b122594b0d546a7e2e21c";
      "libc/src/__support/CPP/type_traits/enable_if.h" = "d5c360cbfc74283eb2ac17089607f740d0ee874cea6dba1bd598404364f924d6";
      "libc/src/__support/CPP/type_traits/false_type.h" = "a4b8de2e728c787d64f23ddc363de6c79d3873ba11446ea437b19da00d13972d";
      "libc/src/__support/CPP/type_traits/has_unique_object_representations.h" = "47c255fce1da848fdfacc0869b8f350066fe998439c821bf337a05c8faca37f3";
      "libc/src/__support/CPP/type_traits/integral_constant.h" = "43bf74239a5d69812c4aff16603aa80d2b39498a4628d7bbd4dd2be135473c70";
      "libc/src/__support/CPP/type_traits/invoke.h" = "1bcc5872ffb795c0385d3f1384d2fe3ecdac88346af0067d1aaf74ec1c89f394";
      "libc/src/__support/CPP/type_traits/invoke_result.h" = "bd95e0166f8e424f77c94aaa70660155fcd2d77af270b4021e5d5645bd4a176c";
      "libc/src/__support/CPP/type_traits/is_arithmetic.h" = "7c81ee9037216e29afbf75401d15773a53ec23fe49a4e5e5de6765ab1b7269a3";
      "libc/src/__support/CPP/type_traits/is_array.h" = "dc7c5f40390770e5c3864098411ab9bd712f3b01eb75720f05a4d0a671494767";
      "libc/src/__support/CPP/type_traits/is_base_of.h" = "beffe971074adaa39b08824e58e23d4052b1972d805c6d6ed75c6c4f33fea60a";
      "libc/src/__support/CPP/type_traits/is_class.h" = "42210e9500a70f4a8ee77fe2d8362d00e81e5fc50f6cb18705eca75456595499";
      "libc/src/__support/CPP/type_traits/is_complex.h" = "2c18c39f6f77dd3019d3cb7e7495e0b7bcc86715222ff8366fc384de7dd3d3c9";
      "libc/src/__support/CPP/type_traits/is_const.h" = "529905320a2def61fbb656bcf65fa9f68984b74ff22d73fbb1d22fa530a7b1a9";
      "libc/src/__support/CPP/type_traits/is_constant_evaluated.h" = "17964d270de81197101c8d90485a361853f3c9ee27263ae37856e5ef95da777f";
      "libc/src/__support/CPP/type_traits/is_convertible.h" = "731b42f6fb289be2efac5d6accb637bfdbadd5f41b13bb7a7285c9cb6af79f25";
      "libc/src/__support/CPP/type_traits/is_copy_assignable.h" = "ba3c0c25ef47d917ada6b595787aab82c6ef1de3eed4279a4ea28399bd1bf343";
      "libc/src/__support/CPP/type_traits/is_copy_constructible.h" = "008981be8da6bbc3afed4a3821da1ea84dd972306b5d1f18f80c45a12093da42";
      "libc/src/__support/CPP/type_traits/is_destructible.h" = "9205e7185b329c3e7762afaf3f6c2e4dda966bc7fcef37744d3ef87827b93c55";
      "libc/src/__support/CPP/type_traits/is_enum.h" = "e9cbccc3b8995b663fa71e0f607b6e75a5eae792592409b342cd80e5c90898a2";
      "libc/src/__support/CPP/type_traits/is_fixed_point.h" = "06c89f063a4f867729a9fe2d77d0f1e0f26b1e46c8b10e81b27ffcef196ed87b";
      "libc/src/__support/CPP/type_traits/is_floating_point.h" = "3e60201074dcd81bc927ac3242b5658cdcdc03ab7100a56bfc87d7b4a80d8e62";
      "libc/src/__support/CPP/type_traits/is_function.h" = "d89f1c400b0825bba2fc6f7efe5225a3e41f1135fafbebbebbbc1f0650b1bbcd";
      "libc/src/__support/CPP/type_traits/is_integral.h" = "be8fff4cc3666d8992d310ae833657084eddb14110f903302b656083b4a92cec";
      "libc/src/__support/CPP/type_traits/is_lvalue_reference.h" = "cf4a9b93b5d0e5ea11bab046d57581fec1848a1081663a8a2903582984ccb2c9";
      "libc/src/__support/CPP/type_traits/is_member_pointer.h" = "3bc303a9f8791e316cc3fe74cc51789db05b96220e118d00184bf0555a929dd2";
      "libc/src/__support/CPP/type_traits/is_move_assignable.h" = "afb2104c9eb287688d842e33b864807b20127b3512c540728673d393418f0350";
      "libc/src/__support/CPP/type_traits/is_move_constructible.h" = "c95843514b2015c82f60d4822620ee9f1f6e93086a7405b0ca997dce63c3390c";
      "libc/src/__support/CPP/type_traits/is_null_pointer.h" = "c9cb3e4d760b4668ebfe562c5ca8f0e3d2acfb9452e77d3dd3db3076f7cf0fb4";
      "libc/src/__support/CPP/type_traits/is_object.h" = "e6699d0bb2c281953850510233ba96ffb9f6652c653041746ef9a5b755b28943";
      "libc/src/__support/CPP/type_traits/is_pointer.h" = "c8e3190c920ef43b005aff035be389466a5e4541add7390e7b786e7ba809ef43";
      "libc/src/__support/CPP/type_traits/is_reference.h" = "0038d53f09e175cd3b4ebfb1cd64905e8e4163da73af93362af36bef185676cb";
      "libc/src/__support/CPP/type_traits/is_rvalue_reference.h" = "ed403b81ecbf4c43c0e2b27aeae0ba94dec98f8f4f2dd548a274d0e85c4353f7";
      "libc/src/__support/CPP/type_traits/is_same.h" = "74daede907df025779b94241e9fa10d53260ed24c52f38cb56c93fd9076e22d8";
      "libc/src/__support/CPP/type_traits/is_scalar.h" = "7bd3331a0355f28480aada6b9721607ce71e1266a629413d3d16dd0bad789d08";
      "libc/src/__support/CPP/type_traits/is_signed.h" = "94fbbd7b03f8a0379d13a59077befba31d6679a3af13ecae5185ffe574321da8";
      "libc/src/__support/CPP/type_traits/is_trivially_constructible.h" = "2653f581cdf445832dc72705c17369c327764b6cb6796ade2a0edadf35950c83";
      "libc/src/__support/CPP/type_traits/is_trivially_copyable.h" = "50060eeec4366f16e648bcacf9abff8ea0d0ec089699c6d6e217851f5dc66a4f";
      "libc/src/__support/CPP/type_traits/is_trivially_destructible.h" = "1df8de725bb5dbd8cc6e11e639271a8f7e913073f51c0e134b53b7b9142ba899";
      "libc/src/__support/CPP/type_traits/is_union.h" = "fb6acc5fb26edf7f5d22bd91463cad0db6c09402d1f3a7089f5758b1350fc276";
      "libc/src/__support/CPP/type_traits/is_unsigned.h" = "fd51821e1f73699025aaa8aaa9074a18ccd66b28a4f64d3a80dfb451a1f88a32";
      "libc/src/__support/CPP/type_traits/is_void.h" = "bc64bdc46ec4d650429c8f7a3d782e5809385e8c76c7e2c1f1e6fc3c325d27a5";
      "libc/src/__support/CPP/type_traits/make_signed.h" = "e709c3a504402d84894365aeac63f2697f41388117aaf24e03183efaeb16d8c2";
      "libc/src/__support/CPP/type_traits/make_unsigned.h" = "29f471097b205e69b11320c40f58e7411b1160de4815cb9b499fc68bc68b33ea";
      "libc/src/__support/CPP/type_traits/remove_all_extents.h" = "4daf6b639b3036f35d2bd8fccf3466901aad767508302831d3f15838371b6789";
      "libc/src/__support/CPP/type_traits/remove_cv.h" = "d2ff553aa2b7107a7ba7c6688bf89177004e6773fbb8e69a58ff2891d5e6675b";
      "libc/src/__support/CPP/type_traits/remove_cvref.h" = "dbd0593b8c1b29496690fa9408f049843b62906fcf32831b463c79556e4b9460";
      "libc/src/__support/CPP/type_traits/remove_extent.h" = "7ae0793eb6e0daf115424f47b7256e79b810801c1e878018df08fc9067e2265d";
      "libc/src/__support/CPP/type_traits/remove_reference.h" = "995e117692af3b126160c3ea7520e206f6694c35ae5d43d79cc995dbce855cee";
      "libc/src/__support/CPP/type_traits/true_type.h" = "a2fa1d166c63b4bb4e8952c8374d0eddbf61f3cff4702ae09fde1b2a2b171b49";
      "libc/src/__support/CPP/type_traits/type_identity.h" = "b2d8ceca585983753db2acb1e96b5fe4e72d5de57f336cfa7e80fe20511ea1c1";
      "libc/src/__support/CPP/type_traits/void_t.h" = "f89033a8d0598d1e957fa995289d8303259f27c1445bcaaa0c305ffcca61a066";
      "libc/src/__support/CPP/utility.h" = "0c9c654c0ca83b8bbb186c1436a5893a919cb3e63d9cf73637401058316c3ea2";
      "libc/src/__support/CPP/utility/declval.h" = "f3869c2bda6765a7df97abe0ec63ec02616dbbe56df5101675375536279a8f65";
      "libc/src/__support/CPP/utility/forward.h" = "4289b79740595823b703136e09330a1e86f1a77a1a694a37507fc3a89c67d5f4";
      "libc/src/__support/CPP/utility/in_place.h" = "04b65476915279603fe749c43503e9cbbb03bd0da39a5007e0264529b80d5095";
      "libc/src/__support/CPP/utility/integer_sequence.h" = "59b986100662c89532435f306a223467aa0d9422ce0f8e7dc935944ec7665a5a";
      "libc/src/__support/CPP/utility/move.h" = "aedb30715e31fe559bb0f2f06c70f1bad2ac012b1fb3ae52737d97eccf4ac01a";
      "libc/src/__support/FPUtil/FPBits.h" = "4de3a82e6b44ff6d719a4ac5f4813a8bf62bf1c4d819575cf4a863d3413da045";
      "libc/src/__support/FPUtil/rounding_mode.h" = "449120f414190d4d8d3fcee0899cd04b5966c313af2cffdbc9487ad6eeaa8a88";
      "libc/src/__support/big_int.h" = "b79f0bdc6180e927bbfdf16092b5211741e24a6881cff0e6d32456a3b88122c0";
      "libc/src/__support/common.h" = "d3d74a2572b6eb33509ec5e996a703776b2642e2d7a49b1949ee3a9c2e22e9c7";
      "libc/src/__support/ctype_utils.h" = "712d9d7d484e9a259282d817bdd03bd2b58c625600b18e4d76328f20095d79c5";
      "libc/src/__support/detailed_powers_of_ten.h" = "56a424bbf240418011f27658f52503874e89b7853231e76435c5084227da1b75";
      "libc/src/__support/high_precision_decimal.h" = "75ba8d466d88a2a72f05e84e8b9dd2862a674588acf4088a7a56c01f88ae7f74";
      "libc/src/__support/libc_assert.h" = "f83decb8a6a027c80e8dbccd4a8ed253463bca9b368f7373a56714c5aee6abac";
      "libc/src/__support/macros/attributes.h" = "dec8a329f06a92ce56e070b69943cef562e9b0b0cfba42a7e9af0814b93f0d12";
      "libc/src/__support/macros/config.h" = "2d927d0574f6d96c698ccb1fcb40a24d3d7f99c7e2a14bc9ac1131a4508396d6";
      "libc/src/__support/macros/null_check.h" = "7d21d6ba41b94367e984d6efb99da8f400d689eff9b737cdcc73f4347b6d6904";
      "libc/src/__support/macros/optimization.h" = "48ddcaf458634fd2d92161f18b4348f5406b15e4268ff7957cc5bdd1bac0a4f4";
      "libc/src/__support/macros/properties/architectures.h" = "973972aba9f81ab37ffa4a70024966d986bc939cbe236db397d132b244060534";
      "libc/src/__support/macros/properties/compiler.h" = "b2f6cb3d13e4a0e6733e22477c3dca14ff44476c63a5ea0b260788ef17fe93aa";
      "libc/src/__support/macros/properties/complex_types.h" = "65e63f890b0a49aa3484af23ea021f48a4252679b6de199144ff6fea3ebea416";
      "libc/src/__support/macros/properties/cpu_features.h" = "3d74b9d0a1b08487f167a0a794e1beb22a74e9098a766a78f8fd882223c580b1";
      "libc/src/__support/macros/properties/os.h" = "da82ac476c0ba817f603852e18515d06487fe93af59e067739b35b47dce321f2";
      "libc/src/__support/macros/properties/types.h" = "a598fb9f0d72924dfe3a7490a7518f263fc5eef6818b7bf92b221093b4b13144";
      "libc/src/__support/macros/sanitizer.h" = "ba248393233c961ec7733ead07bc0caa3681d0091e3ec499d5fe725cd8c202e2";
      "libc/src/__support/math_extras.h" = "09a89beafcc757df637d052fd6130a0d8534bd8d65602c6d1dfa2f946cd93c22";
      "libc/src/__support/number_pair.h" = "e7988e564035464612641dd06020da156aac4b921a094cd0cdd3627e1901cb69";
      "libc/src/__support/sign.h" = "1c598b95ff680a4132fd11f920d0aa51fe8d5bc1d70f546b7b1e72a1a5aeee53";
      "libc/src/__support/str_to_float.h" = "794ca5410fb9226bbade71e29fbd3e43156b5caca3959582b6ab3dc7d4cdde8c";
      "libc/src/__support/str_to_integer.h" = "420e4759baf5d2ff6fee77d136c1a03d9bd4e68414c2739775eaed3677c2c603";
      "libc/src/__support/str_to_num_result.h" = "4c7f2914ade660a423f1ff74aef7a8195150f5b03e6d1943818dafde7b21b8a4";
      "libc/src/__support/uint128.h" = "c7f7c81017ce5d295a0aa4f2b334be9003d3200eb49040f30e02a87c4bef4d83";
    };
  };
}
