---
title: Swing에 Retrofit2 적용하기
description: Java Swing 프로젝트의 Apache HttpClient 보일러플레이트 코드를 Retrofit2 인터페이스와 Kotlin object 싱글턴으로 리팩토링한 과정을 정리합니다.
date: 2024-06-17 12:00:00 +0000
tags: [java, swing, refactoring, rest-client]
alt_url: /en/posts/java-swing-refactoring-retrofit2/
image:
  path: /assets/images/2024-06-15/java-swing-thumbnail.png
---

> Java Swing 음식점 프로젝트의 HTTP 호출부에 반복되던 Apache HttpClient 보일러플레이트를 **Retrofit2 인터페이스**와 **Kotlin `object` 싱글턴**으로 정리한 과정을 기록합니다. 선언형 인터페이스 전환의 트레이드오프와 Swing EDT·컨버터 매핑에서 주의할 지점까지 함께 짚습니다.

> 아래 예제는 리팩토링 당시 기준인 **Retrofit 2.11.0, OkHttp 4.12.0, JVM Kotlin/Java 혼합 환경**을 바탕으로 작성했습니다.
{: .prompt-info }

## 1. 기존 Apache HttpClient 코드의 한계와 대안 비교

기존 자바 프로젝트의 `build.gradle`을 열어 보니 **Apache HttpClient**를 직접 호출해 REST API와 통신하고 있었고, JSON 파싱 라이브러리도 Gson, json-simple, Jackson이 뒤섞여 있었습니다.

```groovy
dependencies {
    implementation 'com.google.code.gson:gson:2.8.6'
    implementation 'com.squareup.okhttp3:okhttp:4.12.0'
    implementation 'com.squareup.okhttp3:logging-interceptor:4.12.0'
    implementation group: 'org.apache.httpcomponents', name: 'httpclient', version: '4.5.13'
    implementation 'com.googlecode.json-simple:json-simple:1.1.1'
    implementation 'com.fasterxml.jackson.datatype:jackson-datatype-jsr310:2.17.1'
}
```

Apache HttpClient로 음식점을 검색하던 기존 코드는 다음과 같습니다.

```java
public class SearchHTTP {


    Gson gson = new Gson();

    /**
     * Store 이름 + 위치 검색 메소드
     *
     * @param store (name, location1, location2)
     * @return ArrayList<Store> store
     * @throws IOException
     * @author 김남주
     */
    public ArrayList<StoreDTO> searchStoreByNameWithLocation(StoreDTO store) throws IOException {
        // URL 생성
        CloseableHttpClient Client = HttpClientBuilder.create().build();
        String baseURL = SingleTon.getBaseURL() + "/store/search-name";

        // 파라메터 설정
        HttpGet httpget = new HttpGet(baseURL);
        try {
            URI uri = new URIBuilder(httpget.getURI())
                    .addParameter("location1", store.getLocation1())
                    .addParameter("location2", store.getLocation2()) //콤보박스로 지역 수정할 수 있게
                    .addParameter("name", store.getName()).build();
            httpget.setURI(uri);
        } catch (URISyntaxException t) {
        }

        // HTTP GET method 실행
        HttpResponse response = Client.execute(httpget);

        // 객체화
        if (response.getStatusLine().getStatusCode() == 200) {
            HttpEntity entity = response.getEntity();
            String responseBody = EntityUtils.toString(entity);
            ArrayList<StoreDTO> results = gson.fromJson(responseBody, new TypeToken<ArrayList<StoreDTO>>() {
            }.getType());
            System.out.println(results);
            return results;
        } else {
            return null;
        }
    }
}
```

이 코드는 엔드포인트가 하나 늘 때마다 같은 전송 로직이 그대로 복사되는 구조였습니다.

- 호출마다 `CloseableHttpClient`를 새로 생성하면서도 `close()`를 호출하지 않아 소켓·커넥션 풀 재사용이 되지 않습니다.
- `URISyntaxException`을 빈 `catch` 블록으로 삼키고, `200` 이외 상태 코드는 원인 구분 없이 `null`을 반환합니다.
- 응답 본문을 문자열로 읽은 뒤 `Gson`으로 역직렬화하는 코드와 `System.out.println()` 디버깅 출력이 비즈니스 메서드 안에 섞여 있습니다.
- 선택 검색 조건에 `null`이 들어올 때 쿼리 파라미터를 생략하는 분기를 호출부마다 직접 챙겨야 합니다.

표준 JDK 클라이언트인 `HttpURLConnection`, 기존에 쓰던 `Apache HttpClient`, 그리고 리팩토링 후보인 `Retrofit2`를 비교해 선택 기준을 정리했습니다.

| 기준 | `HttpURLConnection` (JDK 표준) | Apache HttpClient 4.5 | Retrofit2 (+ OkHttp) |
| :--- | :--- | :--- | :--- |
| 추가 의존성 | 없음 (JDK 내장) | `httpclient` 별도 추가 | `retrofit`, `okhttp`, 컨버터 추가 |
| 요청·파라미터 작성 | URL 조립·인코딩·스트림 직접 처리 | `URIBuilder`·`HttpGet` 보일러플레이트 반복 | `@GET`, `@Query`, `@Header`, `@Body` 선언형 매핑 |
| 직렬화·역직렬화 | 문자열 읽은 뒤 수동 파싱 | `EntityUtils` + 수동 `Gson` 호출 | `Converter.Factory`가 DTO로 자동 변환 |
| 커넥션 재사용·로깅 | 기본 Keep-Alive 외 세부 제어 번거로움 | 풀 매니저 직접 구성 필요 | OkHttp 커넥션 풀과 `HttpLoggingInterceptor` 기본 연계 |
| 적합한 상황 | 의존성을 0으로 유지해야 하는 1~2개 단순 호출 | 세밀한 HTTP 전송 정책·프록시 제어가 필요한 경우 | REST 엔드포인트가 여러 개이고 DTO 매핑이 반복되는 클라이언트 |

음식점 검색·상세·등록·위치 조회처럼 정형화된 REST 엔드포인트가 계속 늘어나는 구조에서는 인터페이스 선언만으로 요청 규격을 한눈에 볼 수 있는 **Retrofit2**가 가장 합리적이었습니다. 다만 프로젝트 전체에서 단 한 번만 호출하는 고정 URL이거나, 런타임에 임의의 호스트·스트리밍 프로토콜을 세밀하게 다뤄야 한다면 JDK 11+ `java.net.http.HttpClient`나 OkHttp를 직접 쓰는 편이 불필요한 프록시 추상화를 줄일 수 있습니다.

## 2. Retrofit2 의존성 추가와 컨버터 구성

`build.gradle`에 Retrofit2 본체와 JSON 변환을 담당할 `converter-gson`, 그리고 실제 네트워크 전송과 요청·응답 로깅을 맡을 OkHttp 의존성을 추가합니다.

```groovy
dependencies {
    // RESTful API
    implementation 'com.squareup.retrofit2:retrofit:2.11.0'
    implementation 'com.squareup.retrofit2:converter-gson:2.11.0'

    implementation 'com.squareup.okhttp3:okhttp:4.12.0'
    implementation 'com.squareup.okhttp3:logging-interceptor:4.12.0'
}
```

Retrofit2는 Spring Data JPA의 Repository 인터페이스와 비슷하게 호출 규격만 인터페이스로 선언하면, 런타임에 동적 프록시(`Proxy.newProxyInstance`)를 생성해 실제 HTTP 전송을 OkHttp에 위임합니다. JSON 응답을 DTO로 바꾸는 책임은 별도 컨버터 팩토리가 맡습니다. 여기서는 `converter-gson`을 등록했지만, 프로젝트의 기존 DTO가 Jackson이나 Moshi 어노테이션을 쓰고 있다면 `converter-jackson`이나 `converter-moshi`처럼 **DTO 어노테이션과 일치하는 컨버터**를 선택해야 합니다.

## 3. Retrofit2 인터페이스와 응답 DTO 정의

> `ifconfig.co` API를 호출해 현재 IP 기반 위치 정보를 조회하는 예제로 인터페이스와 DTO 구성을 확인합니다.

Retrofit2는 HTTP 메서드와 경로, 파라미터를 인터페이스 메서드에 어노테이션으로 선언합니다. 반환 타입으로 사용하는 `Call<T>`는 두 가지 실행 방식을 제공합니다. `call.execute()`는 현재 스레드를 블로킹하는 동기 호출이고, `call.enqueue(...)`는 OkHttp의 내부 디스패처 스레드 풀에서 비동기로 요청을 실행한 뒤 콜백을 호출합니다.

```kotlin
import restaurant.DTO.Ifconfig
import retrofit2.Call
import retrofit2.http.GET

/**
 * 위치 정보를 관리하는 Repository
 */
interface LocationRepository {
    /**
     * IP 정보 조회(위치 정보 조회)
     */
    @GET("/json")
    fun getIp(): Call<Ifconfig>
}
```

쿼리 파라미터, 경로 변수, 요청 헤더는 `@Query`, `@Path`, `@Header`, `@Body` 어노테이션으로 표현합니다. 아래는 리팩토링 프로젝트의 음식점 목록 조회 메서드입니다. `@Query` 파라미터에 `null`을 넘기면 Retrofit이 해당 쿼리 키를 요청 URL에서 자동으로 제외하므로, 선택 필터 조합마다 `if (name != null)` 분기를 반복하지 않아도 됩니다.

```kotlin
/**
    * 상점 목록 조회
    * @param latitude 위도
    * @param longitude 경도
    * @param name 상점 이름
    * @param category 음식 종류
    * @return 상점 목록
    */
@GET("/store")
fun getStoreList(
    @Query("latitude") latitude: Double? = null,
    @Query("longitude") longitude: Double? = null,
    @Query("name") name: String? = null,
    @Query("category") category: FoodType? = null,
): Call<MutableList<StoreHeaderDto>>
```

인증 토큰과 요청 본문을 함께 보내야 하는 등록 API는 `@Header`와 `@Body`를 조합합니다.

```kotlin
/**
    * 상점 등록
    * @param token 사용자 토큰
    * @param storeRequestDto 상점 정보
    */
@POST("/store")
fun registerStore(
    @Header("Authorization") token: String,
    @Body storeRequestDto: StoreRequestDto
): Call<StoreHeaderDto>
```

JSON 응답을 받을 DTO 클래스는 [Json to Kotlin Class](https://transform.tools/json-to-kotlin/) 같은 변환 도구를 활용하면 빠르게 초안을 만들 수 있습니다. 아래는 당시 프로젝트에 작성했던 `Ifconfig` 응답 DTO입니다.

```kotlin
import com.fasterxml.jackson.annotation.JsonProperty

data class Ifconfig(
    val ip: String,
    @JsonProperty("ip_decimal")
    val ipDecimal: Long,
    val country: String,
    @JsonProperty("country_iso")
    val countryIso: String,
    @JsonProperty("country_eu")
    val countryEu: Boolean,
    @JsonProperty("region_name")
    val regionName: String,
    @JsonProperty("region_code")
    val regionCode: String,
    @JsonProperty("zip_code")
    val zipCode: String,
    val city: String,
    val latitude: Double,
    val longitude: Double,
    @JsonProperty("time_zone")
    val timeZone: String,
    val asn: String,
    @JsonProperty("asn_org")
    val asnOrg: String,
    @JsonProperty("user_agent")
    val userAgent: UserAgent,
)

data class UserAgent(
    val product: String,
    val version: String,
    val comment: String,
    @JsonProperty("raw_value")
    val rawValue: String,
)
```

위 DTO처럼 `snake_case` 필드가 포함된 응답을 받을 때는 컨버터와 어노테이션의 짝을 반드시 맞춰야 합니다. 당시 코드에는 Jackson의 `@JsonProperty`가 붙어 있었는데, `GsonConverterFactory`는 `@JsonProperty`를 인식하지 못하고 Gson의 `@SerializedName`이나 `FieldNamingPolicy.LOWER_CASE_WITH_UNDERSCORES` 설정을 읽습니다. 반대로 Jackson 어노테이션을 그대로 쓰려면 `converter-jackson`을 등록해야 `region_name`, `time_zone` 같은 필드가 누락되지 않습니다.

## 4. Kotlin `object` 싱글턴으로 Retrofit 인스턴스 공유하기

Retrofit 인스턴스와 내부 `OkHttpClient`는 커넥션 풀과 스레드 풀을 보유하므로 요청마다 새로 만들면 비용이 큽니다. Kotlin의 `object` 선언을 사용하면 JVM 내에서 싱글턴 인스턴스를 한 번만 초기화하고, Java와 Kotlin 호출부 모두에서 같은 `LocationRepository` 프록시를 재사용할 수 있습니다.

```kotlin
import restaurant.api.LocationRepository
import restaurant.api.StoreRepository
import restaurant.api.UserRepository
import retrofit2.Retrofit
import retrofit2.converter.gson.GsonConverterFactory


object RetrofitProvider {

    private fun locationServer(): Retrofit {
        return Retrofit.Builder()
            .baseUrl("https://ifconfig.co/")
            .addConverterFactory(GsonConverterFactory.create())
            .build()
    }

    val locationRepository: LocationRepository = locationServer().create(LocationRepository::class.java)
}

```

싱글턴 프로바이더 패턴은 설정이 한 곳에 모여 간편하지만, 단위 테스트에서 가짜 서버나 목(Mock) 구현체를 주입하기 어렵다는 트레이드오프가 있습니다. 테스트 가능성을 높이려면 화면·서비스 클래스가 `RetrofitProvider.INSTANCE`를 직접 참조하기보다 생성자로 `LocationRepository` 인터페이스를 주입받고, `RetrofitProvider`는 앱 진입점에서 구현체를 조립하는 용도로만 제한하는 편이 유지보수에 유리합니다.

## 5. Java 코드에서 호출하기와 Swing EDT 주의사항

Java 코드에서 Kotlin `object`에 접근할 때는 컴파일러가 생성하는 `INSTANCE` 필드를 통해 프로퍼티를 꺼냅니다. 아래는 `main` 메서드에서 위치 조회 API를 동기 호출해 로그로 확인한 예제입니다.

```java
@Slf4j
public class App {
    public static void main(String[] args) throws IOException {
        LocationRepository locationRepository = RetrofitProvider.INSTANCE.getLocationRepository();
        Auth.INSTANCE.setLocation(locationRepository.getIp().execute().body());
        log.info("IP : {}", Auth.INSTANCE.getLocation().getIp());
        log.info("Contry : {}", Auth.INSTANCE.getLocation().getCountry());
        log.info("Latitude : {}", Auth.INSTANCE.getLocation().getLatitude());
        log.info("Longitude : {}", Auth.INSTANCE.getLocation().getLongitude());
    }
}
```

실제 실행 시 위치 조회 API 응답이 로그로 출력되는 것을 확인했습니다.

![요청 결과](/assets/images/2024-06-17/screenshot-1.png)
_그림 1. `RetrofitProvider`를 통해 호출한 위치 조회 API 응답 결과(IP 블러 처리)._

> Swing 버튼의 `ActionListener` 안에서 `call.execute()`를 직접 호출하면 네트워크 응답이 올 때까지 Event Dispatch Thread(EDT)가 멈춰 화면이 얼어붙습니다. UI 이벤트 핸들러에서는 반드시 `SwingWorker`나 `call.enqueue()`로 비동기 실행한 뒤, 화면 갱신만 `SwingUtilities.invokeLater(...)`로 EDT에 넘겨야 합니다. 또한 HTTP 4xx/5xx 응답은 `IOException`을 던지지 않고 `response.isSuccessful() == false`와 `body() == null`로 돌아오므로, 역직렬화 결과를 전역 상태에 넣기 전에 상태 코드와 null 여부를 먼저 확인해야 합니다.
{: .prompt-warning }

Retrofit2의 어노테이션과 인터셉터 활용 예제는 별도로 정리한 [레트로핏2 사용법](https://gdsc-deu.github.io/blog/2024/05/27/Retrofit2.html)에서도 확인할 수 있습니다.

## 정리

![Retrofit2(StoreRepository.kt)와 기존 Apache HttpClient(StoreHTTP.java) 코드 비교 화면](/assets/images/2024-06-17/screenshot-2.png)
_그림 2. Retrofit2(`StoreRepository.kt`) 인터페이스와 기존 Apache HttpClient(`StoreHTTP.java`) 구현 비교._

기존 Apache HttpClient 기반 호출 코드를 Retrofit2로 옮기면서 URL 조립, 쿼리 파라미터 null 분기, 수동 JSON 파싱이 인터페이스와 컨버터 계층으로 분리되었습니다. 덕분에 화면과 서비스 코드는 어떤 엔드포인트에 어떤 파라미터를 넘기는지만 읽어도 의도를 파악할 수 있게 되었습니다.

실제 Swing 프로젝트에서 HTTP 클라이언트를 Retrofit2로 전환한 뒤 아래 항목을 점검합니다.

- [ ] `Retrofit`과 `OkHttpClient` 인스턴스를 호출마다 새로 만들지 않고 싱글턴 또는 주입된 단일 인스턴스로 재사용합니다.
- [ ] 등록한 컨버터(`GsonConverterFactory` / `JacksonConverterFactory`)와 DTO의 직렬화 어노테이션(`@SerializedName` / `@JsonProperty`)이 일치하는지 `snake_case` 필드로 확인합니다.
- [ ] Swing UI 리스너에서는 `execute()` 동기 호출 대신 `enqueue()` 또는 `SwingWorker`를 사용하고, UI 반영만 `SwingUtilities.invokeLater()`로 넘깁니다.
- [ ] 정상 200 응답뿐 아니라 4xx/5xx(`!response.isSuccessful()`), 빈 응답 본문(`body() == null`), 네트워크 타임아웃 시의 오류 처리 경로를 검증합니다.

{% linkpreview "https://github.com/square/retrofit" %}
{% linkpreview "https://github.com/square/okhttp" %}
